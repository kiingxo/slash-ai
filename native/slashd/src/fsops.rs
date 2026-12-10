//! File operations: stat/list/read and journaled atomic write/delete/restore.

use crate::rpc::{self, Ctx, Reply};
use crate::store::{self, Entry, Store};
use crate::util::{self, p_bool, p_req_str, p_str, p_u64, RpcError, RpcResult};
use serde_json::{json, Value};
use std::fs::{self, File, OpenOptions};
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU32, Ordering};

const HASH_LIMIT: u64 = 50 * 1024 * 1024;
const READ_DEFAULT: u64 = 512 * 1024;
const READ_MAX: u64 = 8 * 1024 * 1024;
const LIST_CAP: usize = 2000;

pub fn kind_of(ft: &fs::FileType) -> &'static str {
    if ft.is_symlink() {
        "symlink"
    } else if ft.is_dir() {
        "dir"
    } else if ft.is_file() {
        "file"
    } else {
        "other"
    }
}

pub fn mode_str(mode: u32) -> String {
    format!("{:04o}", mode & 0o7777)
}

pub fn parse_mode(v: &Value) -> RpcResult<Option<u32>> {
    match v {
        Value::Null => Ok(None),
        Value::String(s) => {
            let t = s.trim().trim_start_matches("0o");
            u32::from_str_radix(t, 8).map(|m| Some(m & 0o7777)).map_err(|_| RpcError::invalid(format!("invalid mode '{}'", s)))
        }
        Value::Number(n) => n.as_u64().map(|m| Some(m as u32 & 0o7777)).ok_or_else(|| RpcError::invalid("invalid mode")),
        _ => Err(RpcError::invalid("invalid mode")),
    }
}

/// Text if valid UTF-8 without NUL bytes, else base64.
pub fn encode_content(data: &[u8]) -> (Value, Value) {
    if memchr::memchr(0, data).is_none() {
        if let Ok(s) = std::str::from_utf8(data) {
            return (Value::String(s.to_string()), Value::Null);
        }
    }
    (Value::Null, Value::String(util::b64_encode(data)))
}

// ---------------------------------------------------------------------------
// fs.stat

pub fn rpc_stat(_ctx: &Ctx, p: &Value) -> RpcResult<Reply> {
    let path = util::resolve_path(p_req_str(p, "path")?)?;
    let md = match fs::symlink_metadata(&path) {
        Ok(m) => m,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return rpc::ok(json!({"exists": false, "path": path.to_string_lossy()})),
        Err(e) if e.raw_os_error() == Some(libc::ENOTDIR) => return rpc::ok(json!({"exists": false, "path": path.to_string_lossy()})),
        Err(e) => return Err(RpcError::io(&e, &path)),
    };
    let ft = md.file_type();
    let mut v = json!({
        "exists": true,
        "path": path.to_string_lossy(),
        "kind": kind_of(&ft),
        "size": md.len(),
        "mode": mode_str(md.mode()),
        "uid": md.uid(),
        "gid": md.gid(),
        "owner": util::user_name(md.uid()),
        "group": util::group_name(md.gid()),
        "mtime": md.mtime(),
        "sha256": Value::Null,
    });
    if ft.is_symlink() {
        if let Ok(t) = fs::read_link(&path) {
            v["target"] = json!(t.to_string_lossy());
        }
        if let Ok(tm) = fs::metadata(&path) {
            v["target_kind"] = json!(kind_of(&tm.file_type()));
        }
    }
    if ft.is_file() {
        if md.len() <= HASH_LIMIT {
            match util::sha256_file(&path) {
                Ok(h) => v["sha256"] = json!(h),
                Err(e) if e.kind() == io::ErrorKind::PermissionDenied => v["readable"] = json!(false),
                Err(_) => {}
            }
        }
    }
    if ft.is_dir() {
        let readable = fs::read_dir(&path).is_ok();
        v["readable"] = json!(readable);
    }
    rpc::ok(v)
}

// ---------------------------------------------------------------------------
// fs.list

pub fn rpc_list(ctx: &Ctx, p: &Value) -> RpcResult<Reply> {
    let root = util::resolve_path(p_str(p, "path").unwrap_or("~"))?;
    let depth = p_u64(p, "depth").unwrap_or(1).clamp(1, 4) as usize;
    let hidden = p_bool(p, "hidden").unwrap_or(false);
    let md = fs::metadata(&root).map_err(|e| RpcError::io(&e, &root))?;
    if !md.is_dir() {
        return Err(RpcError::new("not_a_directory", format!("{} is not a directory", root.display())));
    }
    let mut entries: Vec<Value> = Vec::new();
    let mut truncated = false;
    let mut errors = 0u32;
    let mut queue: std::collections::VecDeque<(PathBuf, usize)> = std::collections::VecDeque::new();
    queue.push_back((root.clone(), 1));
    'outer: while let Some((dir, d)) = queue.pop_front() {
        if ctx.cancelled() {
            break;
        }
        let rd = match fs::read_dir(&dir) {
            Ok(r) => r,
            Err(e) => {
                if dir == root {
                    return Err(RpcError::io(&e, &dir));
                }
                errors += 1;
                continue;
            }
        };
        let mut items: Vec<(String, PathBuf, fs::FileType)> = rd
            .flatten()
            .filter_map(|e| {
                let name = e.file_name().to_string_lossy().into_owned();
                if !hidden && name.starts_with('.') {
                    return None;
                }
                let ft = e.file_type().ok()?;
                Some((name, e.path(), ft))
            })
            .collect();
        items.sort_by(|a, b| a.0.cmp(&b.0));
        for (name, path, ft) in items {
            if entries.len() >= LIST_CAP {
                truncated = true;
                break 'outer;
            }
            let md = fs::symlink_metadata(&path).ok();
            entries.push(json!({
                "path": path.to_string_lossy(),
                "name": name,
                "kind": kind_of(&ft),
                "size": md.as_ref().map(|m| m.len()).unwrap_or(0),
                "mtime": md.as_ref().map(|m| m.mtime()).unwrap_or(0),
                "mode": md.as_ref().map(|m| mode_str(m.mode())),
                "depth": d,
            }));
            if ft.is_dir() && d < depth {
                queue.push_back((path, d + 1));
            }
        }
    }
    rpc::ok(json!({"path": root.to_string_lossy(), "entries": entries, "truncated": truncated, "errors": errors}))
}

// ---------------------------------------------------------------------------
// fs.read

pub fn rpc_read(_ctx: &Ctx, p: &Value) -> RpcResult<Reply> {
    let path = util::resolve_path(p_req_str(p, "path")?)?;
    let offset = p_u64(p, "offset").unwrap_or(0);
    let max = p_u64(p, "max_bytes").unwrap_or(READ_DEFAULT).clamp(1, READ_MAX);
    let md = fs::metadata(&path).map_err(|e| RpcError::io(&e, &path))?;
    if md.is_dir() {
        return Err(RpcError::new("is_directory", format!("{} is a directory", path.display())).with("path", json!(path.to_string_lossy())));
    }
    let mut f = File::open(&path).map_err(|e| RpcError::io(&e, &path))?;
    if offset > 0 {
        f.seek(SeekFrom::Start(offset)).map_err(|e| RpcError::io(&e, &path))?;
    }
    let mut data = Vec::with_capacity(max.min(md.len().saturating_sub(offset).max(4096)) as usize);
    (&mut f).take(max + 1).read_to_end(&mut data).map_err(|e| RpcError::io(&e, &path))?;
    let mut truncated = data.len() as u64 > max;
    data.truncate(max as usize);
    let size = if md.is_file() && md.len() > 0 { md.len() } else { offset + data.len() as u64 };
    if md.is_file() && md.len() > 0 && offset + (data.len() as u64) < md.len() {
        truncated = true;
    }
    // sha256 of the whole file (needed for expect_sha256 on write).
    let sha = if !truncated && offset == 0 {
        Some(util::sha256_bytes(&data))
    } else if md.is_file() && md.len() <= HASH_LIMIT {
        util::sha256_file(&path).ok()
    } else {
        None
    };
    // Don't split a UTF-8 sequence at the cut: trim an incomplete tail.
    let mut body: &[u8] = &data;
    if truncated {
        if let Err(e) = std::str::from_utf8(body) {
            if e.error_len().is_none() && body.len() - e.valid_up_to() < 4 {
                body = &body[..e.valid_up_to()];
            }
        }
    }
    let (content, b64) = encode_content(body);
    rpc::ok(json!({
        "path": path.to_string_lossy(),
        "content": content,
        "base64": b64,
        "size": size,
        "offset": offset,
        "length": body.len(),
        "sha256": sha,
        "mode": mode_str(md.mode()),
        "mtime": md.mtime(),
        "truncated": truncated,
    }))
}

// ---------------------------------------------------------------------------
// Journaled write / delete

static TMP_COUNTER: AtomicU32 = AtomicU32::new(0);

pub struct Existing {
    pub data: Option<Vec<u8>>, // None if too large to keep in memory / store
    pub sha: String,
    pub md: fs::Metadata,
}

/// Read the current file (if any) for journaling.
pub fn read_existing(path: &Path) -> RpcResult<Option<Existing>> {
    let md = match fs::symlink_metadata(path) {
        Ok(m) => m,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(RpcError::io(&e, path)),
    };
    if md.is_dir() {
        return Err(RpcError::new("is_directory", format!("{} is a directory", path.display())).with("path", json!(path.to_string_lossy())));
    }
    if !md.is_file() {
        return Err(RpcError::new("not_a_file", format!("{} is not a regular file", path.display())).with("path", json!(path.to_string_lossy())));
    }
    if md.len() <= store::MAX_OBJECT {
        let data = fs::read(path).map_err(|e| RpcError::io(&e, path))?;
        let sha = util::sha256_bytes(&data);
        Ok(Some(Existing { data: Some(data), sha, md }))
    } else {
        let sha = util::sha256_file(path).map_err(|e| RpcError::io(&e, path))?;
        Ok(Some(Existing { data: None, sha, md }))
    }
}

/// Follow a symlink at `path` so writes replace the target, not the link.
fn resolve_target(path: &Path) -> RpcResult<PathBuf> {
    match fs::symlink_metadata(path) {
        Ok(md) if md.file_type().is_symlink() => match fs::canonicalize(path) {
            Ok(t) => Ok(t),
            Err(_) => {
                // Dangling link: write to where it points.
                let t = fs::read_link(path).map_err(|e| RpcError::io(&e, path))?;
                Ok(util::normalize(&if t.is_absolute() { t } else { path.parent().unwrap_or(Path::new("/")).join(t) }))
            }
        },
        _ => Ok(path.to_path_buf()),
    }
}

fn fsync_dir(dir: &Path) {
    if let Ok(f) = File::open(dir) {
        let _ = f.sync_all();
    }
}

/// Atomically replace `path` with `data`. Preserves mode/owner of an existing file.
pub fn atomic_write(path: &Path, data: &[u8], mode: Option<u32>, existing: Option<&fs::Metadata>, mkdirs: bool) -> RpcResult<()> {
    let dir = path.parent().ok_or_else(|| RpcError::invalid("path has no parent directory"))?;
    let name = path.file_name().ok_or_else(|| RpcError::invalid("path has no file name"))?.to_string_lossy().into_owned();
    if !dir.exists() {
        if mkdirs {
            fs::create_dir_all(dir).map_err(|e| RpcError::io(&e, dir))?;
        } else {
            return Err(RpcError::new("not_found", format!("directory {} does not exist", dir.display())));
        }
    }
    let tmp = dir.join(format!(".{}.slashd-{}-{}.tmp", util::trunc_chars(&name, 100), std::process::id(), TMP_COUNTER.fetch_add(1, Ordering::Relaxed)));
    let final_mode = mode.or_else(|| existing.map(|m| m.mode() & 0o7777)).unwrap_or(0o644);
    let res = (|| -> io::Result<()> {
        let mut f = OpenOptions::new().write(true).create_new(true).mode(0o600).open(&tmp)?;
        f.write_all(data)?;
        f.sync_all()?;
        if let Some(md) = existing {
            let me = util::euid();
            if me == 0 || md.uid() == me {
                // Owner change may legitimately fail (gid not ours); ignore.
                let _ = std::os::unix::fs::fchown(&f, Some(md.uid()), Some(md.gid()));
            }
        }
        f.set_permissions(fs::Permissions::from_mode(final_mode))?;
        drop(f);
        fs::rename(&tmp, path)
    })();
    if let Err(e) = res {
        let _ = fs::remove_file(&tmp);
        return Err(RpcError::io(&e, path));
    }
    fsync_dir(dir);
    Ok(())
}

/// Store old/new versions and append a journal entry. Never fails the caller.
#[allow(clippy::too_many_arguments)]
pub fn journal(
    st: &Store,
    path: &Path,
    op: &str,
    prev: Option<&Existing>,
    new_data: Option<&[u8]>,
    new_sha: Option<String>,
    reason: Option<String>,
) -> (String, bool) {
    let secret = util::is_secret_path(path);
    let mut stored = !secret;
    if !secret {
        if let Some(p) = prev {
            match &p.data {
                Some(d) => stored &= st.put_with_sha(d, &p.sha).is_ok(),
                None => stored = false,
            }
        }
        if let (Some(d), Some(s)) = (new_data, &new_sha) {
            if d.len() as u64 <= store::MAX_OBJECT {
                stored &= st.put_with_sha(d, s).is_ok();
            } else {
                stored = false;
            }
        }
    }
    let e = Entry {
        version_id: store::new_version_id(),
        ts: util::now_s(),
        path: path.to_string_lossy().into_owned(),
        prev_sha256: prev.map(|p| p.sha.clone()),
        sha256: new_sha,
        op: op.into(),
        reason,
        size: new_data.map(|d| d.len() as u64).or(prev.map(|p| p.md.len())),
        prev_mode: prev.map(|p| mode_str(p.md.mode())),
        stored,
        user: Some(util::current_user()),
    };
    let ok = st.append(&e).is_ok();
    // Keep the store bounded (cheap when under the cap).
    let _ = st.prune(crate::daemon::store_cap());
    (e.version_id, ok)
}

pub struct WriteOutcome {
    pub path: PathBuf,
    pub prev_sha: Option<String>,
    pub sha: String,
    pub version_id: String,
    pub journaled: bool,
}

pub fn write_journaled(st: &Store, path: &Path, data: &[u8], expect: Option<&Value>, mode: Option<u32>, mkdirs: bool, reason: Option<String>) -> RpcResult<WriteOutcome> {
    let path = resolve_target(path)?;
    let existing = read_existing(&path)?;
    if let Some(exp) = expect {
        let cur = existing.as_ref().map(|e| e.sha.clone());
        let matches = match exp {
            Value::Null => true,
            Value::String(s) if s.is_empty() => cur.is_none(),
            Value::String(s) => cur.as_deref() == Some(s.to_ascii_lowercase().as_str()),
            _ => return Err(RpcError::invalid("expect_sha256 must be a string")),
        };
        if !matches {
            return Err(RpcError::new("conflict", format!("{} changed on the server since it was read", path.display()))
                .with("current_sha256", json!(cur))
                .with("path", json!(path.to_string_lossy())));
        }
    }
    let sha = util::sha256_bytes(data);
    atomic_write(&path, data, mode, existing.as_ref().map(|e| &e.md), mkdirs)?;
    let (vid, ok) = journal(st, &path, "write", existing.as_ref(), Some(data), Some(sha.clone()), reason);
    Ok(WriteOutcome { path, prev_sha: existing.map(|e| e.sha), sha, version_id: vid, journaled: ok })
}

pub fn rpc_write(_ctx: &Ctx, p: &Value) -> RpcResult<Reply> {
    let path = util::resolve_path(p_req_str(p, "path")?)?;
    let data: Vec<u8> = if let Some(c) = p_str(p, "content") {
        c.as_bytes().to_vec()
    } else if let Some(b) = p_str(p, "base64") {
        util::b64_decode(b).ok_or_else(|| RpcError::invalid("invalid base64"))?
    } else {
        return Err(RpcError::invalid("one of 'content' or 'base64' is required"));
    };
    let mode = parse_mode(p.get("mode").unwrap_or(&Value::Null))?;
    let mkdirs = p_bool(p, "mkdirs").unwrap_or(true);
    let reason = p_str(p, "reason").map(|s| util::trunc_chars(s, 500));
    let st = Store::open_default();
    let o = write_journaled(&st, &path, &data, p.get("expect_sha256"), mode, mkdirs, reason)?;
    rpc::ok(json!({
        "path": o.path.to_string_lossy(),
        "prev_sha256": o.prev_sha,
        "sha256": o.sha,
        "version_id": o.version_id,
        "size": data.len(),
        "journaled": o.journaled,
    }))
}

pub fn delete_journaled(st: &Store, path: &Path, reason: Option<String>) -> RpcResult<(Option<String>, String)> {
    let md = fs::symlink_metadata(path).map_err(|e| RpcError::io(&e, path))?;
    if md.file_type().is_symlink() {
        // Deleting a link removes the link only; journal its target text.
        fs::remove_file(path).map_err(|e| RpcError::io(&e, path))?;
        let (vid, _) = journal(st, path, "delete", None, None, None, reason);
        return Ok((None, vid));
    }
    let existing = read_existing(path)?.ok_or_else(|| RpcError::new("not_found", format!("{} does not exist", path.display())))?;
    fs::remove_file(path).map_err(|e| RpcError::io(&e, path))?;
    if let Some(dir) = path.parent() {
        fsync_dir(dir);
    }
    let (vid, _) = journal(st, path, "delete", Some(&existing), None, None, reason);
    Ok((Some(existing.sha), vid))
}

pub fn rpc_delete(_ctx: &Ctx, p: &Value) -> RpcResult<Reply> {
    let path = util::resolve_path(p_req_str(p, "path")?)?;
    if path == Path::new("/") {
        return Err(RpcError::invalid("refusing to delete /"));
    }
    let reason = p_str(p, "reason").map(|s| util::trunc_chars(s, 500));
    let st = Store::open_default();
    let (prev, vid) = delete_journaled(&st, &path, reason)?;
    rpc::ok(json!({"path": path.to_string_lossy(), "prev_sha256": prev, "version_id": vid}))
}

// ---------------------------------------------------------------------------
// History / restore / object

pub fn entry_json(e: &Entry) -> Value {
    json!({
        "version_id": e.version_id,
        "ts": e.ts,
        "path": e.path,
        "prev_sha256": e.prev_sha256,
        "sha256": e.sha256,
        "op": e.op,
        "reason": e.reason,
        "size": e.size,
        "stored": e.stored,
        "user": e.user,
    })
}

pub fn rpc_history(_ctx: &Ctx, p: &Value) -> RpcResult<Reply> {
    let limit = p_u64(p, "limit").unwrap_or(100).clamp(1, 5000) as usize;
    let filter = match p_str(p, "path") {
        Some(s) if !s.is_empty() => Some(util::resolve_path(s)?.to_string_lossy().into_owned()),
        _ => None,
    };
    let op = p_str(p, "op").map(String::from);
    let st = Store::open_default();
    let entries: Vec<Value> = st
        .entries()
        .iter()
        .rev()
        .filter(|e| match &filter {
            Some(f) => e.path == *f || (e.path.starts_with(f.as_str()) && e.path.as_bytes().get(f.len()) == Some(&b'/')) || f == "/",
            None => true,
        })
        .filter(|e| op.as_ref().map_or(true, |o| &e.op == o))
        .take(limit)
        .map(entry_json)
        .collect();
    rpc::ok(json!({"entries": entries}))
}

pub fn rpc_restore(_ctx: &Ctx, p: &Value) -> RpcResult<Reply> {
    let vid = p_req_str(p, "version_id")?;
    // which = "prev" (default: undo this change) | "this" (re-apply this version)
    let which = p_str(p, "which").unwrap_or("prev");
    let st = Store::open_default();
    let e = st.find(vid).ok_or_else(|| RpcError::new("not_found", format!("version {} not found", vid)))?;
    let path = PathBuf::from(&e.path);
    let target_sha = match which {
        "this" | "after" => e.sha256.clone(),
        _ => e.prev_sha256.clone(),
    };
    let reason = Some(format!("restore {}{}", vid, p_str(p, "reason").map(|r| format!(": {}", util::trunc_chars(r, 400))).unwrap_or_default()));
    match target_sha {
        None => {
            // The file did not exist at that point: undo = delete it.
            match fs::symlink_metadata(&path) {
                Ok(_) => {
                    let (prev, nvid) = delete_journaled(&st, &path, reason)?;
                    rpc::ok(json!({"path": e.path, "op": "delete", "prev_sha256": prev, "sha256": null, "version_id": nvid}))
                }
                Err(_) => rpc::ok(json!({"path": e.path, "op": "noop", "prev_sha256": null, "sha256": null, "version_id": null})),
            }
        }
        Some(sha) => {
            let data = st.get(&sha)?;
            let mode = if which == "prev" { e.prev_mode.as_ref().and_then(|m| u32::from_str_radix(m, 8).ok()) } else { None };
            let o = write_journaled(&st, &path, &data, None, mode, true, reason)?;
            rpc::ok(json!({"path": e.path, "op": "write", "prev_sha256": o.prev_sha, "sha256": o.sha, "version_id": o.version_id}))
        }
    }
}

pub fn rpc_object(_ctx: &Ctx, p: &Value) -> RpcResult<Reply> {
    let sha = p_req_str(p, "sha256")?.to_ascii_lowercase();
    if !util::is_sha256(&sha) {
        return Err(RpcError::invalid("invalid sha256"));
    }
    let data = Store::open_default().get(&sha)?;
    let (content, b64) = encode_content(&data);
    rpc::ok(json!({"sha256": sha, "size": data.len(), "content": content, "base64": b64}))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tmp(name: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("slashd-fs-{}-{}-{}", name, std::process::id(), util::now_ms()));
        fs::create_dir_all(&d).unwrap();
        d
    }

    #[test]
    fn write_conflict_restore_cycle() {
        let d = tmp("cycle");
        let st = Store { root: d.join("store") };
        let f = d.join("sub/app.conf");
        let o1 = write_journaled(&st, &f, b"v1\n", None, Some(0o640), true, Some("init".into())).unwrap();
        assert!(o1.prev_sha.is_none());
        assert_eq!(fs::read(&f).unwrap(), b"v1\n");
        assert_eq!(fs::metadata(&f).unwrap().mode() & 0o777, 0o640);

        // Conflict when the expected sha is stale.
        let err = write_journaled(&st, &f, b"v2\n", Some(&json!(util::sha256_bytes(b"other"))), None, true, None).err().unwrap();
        assert_eq!(err.code, "conflict");
        assert_eq!(err.extra.unwrap()["current_sha256"], json!(o1.sha));

        let o2 = write_journaled(&st, &f, b"v2\n", Some(&json!(o1.sha)), None, true, None).unwrap();
        assert_eq!(o2.prev_sha.as_deref(), Some(o1.sha.as_str()));
        assert_eq!(fs::metadata(&f).unwrap().mode() & 0o777, 0o640, "mode preserved");
        assert_eq!(st.get(&o1.sha).unwrap(), b"v1\n");

        // Undo the second write.
        let e2 = st.find(&o2.version_id).unwrap();
        let data = st.get(e2.prev_sha256.as_ref().unwrap()).unwrap();
        write_journaled(&st, &f, &data, None, None, true, Some("restore".into())).unwrap();
        assert_eq!(fs::read(&f).unwrap(), b"v1\n");

        let (prev, _) = delete_journaled(&st, &f, None).unwrap();
        assert_eq!(prev.as_deref(), Some(o1.sha.as_str()));
        assert!(!f.exists());
        let ops: Vec<String> = st.entries().iter().map(|e| e.op.clone()).collect();
        assert_eq!(ops, vec!["write", "write", "write", "delete"]);
        // No temp files left behind.
        assert_eq!(fs::read_dir(d.join("sub")).unwrap().count(), 0);
        let _ = fs::remove_dir_all(&d);
    }

    #[test]
    fn secrets_not_stored() {
        let d = tmp("secret");
        let st = Store { root: d.join("store") };
        let f = d.join(".env");
        let o = write_journaled(&st, &f, b"KEY=1", None, None, true, None).unwrap();
        assert!(!st.has(&o.sha));
        assert!(!st.entries()[0].stored);
        let _ = fs::remove_dir_all(&d);
    }

    #[test]
    fn symlink_write_targets_file() {
        let d = tmp("link");
        let st = Store { root: d.join("store") };
        fs::write(d.join("real.conf"), "a").unwrap();
        std::os::unix::fs::symlink(d.join("real.conf"), d.join("link.conf")).unwrap();
        write_journaled(&st, &d.join("link.conf"), b"b", None, None, true, None).unwrap();
        assert!(fs::symlink_metadata(d.join("link.conf")).unwrap().file_type().is_symlink());
        assert_eq!(fs::read(d.join("real.conf")).unwrap(), b"b");
        let _ = fs::remove_dir_all(&d);
    }

    #[test]
    fn content_encoding() {
        assert_eq!(encode_content(b"hi").0, json!("hi"));
        assert_eq!(encode_content(b"\x00\x01").1, json!("AAE="));
        assert_eq!(encode_content(&[0xff, 0xfe]).0, Value::Null);
        assert_eq!(parse_mode(&json!("0755")).unwrap(), Some(0o755));
        assert_eq!(parse_mode(&json!("644")).unwrap(), Some(0o644));
        assert!(parse_mode(&json!("9")).is_err());
    }
}
