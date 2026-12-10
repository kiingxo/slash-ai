//! Incident store: ~/.slash/incidents/<id>.json plus index.json (summaries),
//! shared between the daemon (writer) and RPC sessions (ack, re-investigate,
//! watch). Read-modify-write is serialised with flock on incidents/.lock.

use crate::rpc::{self, Ctx, Reply};
use crate::util::{self, p_bool, p_req_str, p_u64, RpcError, RpcResult};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::fs;
use std::os::unix::io::AsRawFd;
use std::path::PathBuf;
use std::time::Duration;

pub const KEEP: usize = 500;

pub fn dir() -> PathBuf {
    util::slash_dir().join("incidents")
}

fn index_path() -> PathBuf {
    dir().join("index.json")
}

struct Lock(fs::File);

impl Lock {
    fn take() -> RpcResult<Lock> {
        use std::os::unix::fs::PermissionsExt;
        let d = dir();
        fs::create_dir_all(&d).map_err(|e| RpcError::io(&e, &d))?;
        let _ = fs::set_permissions(&d, fs::Permissions::from_mode(0o700));
        let p = d.join(".lock");
        let f = fs::OpenOptions::new().create(true).write(true).truncate(false).open(&p).map_err(|e| RpcError::io(&e, &p))?;
        if unsafe { libc::flock(f.as_raw_fd(), libc::LOCK_EX) } != 0 {
            return Err(RpcError::new("io_error", "cannot lock the incident store"));
        }
        Ok(Lock(f))
    }
}

impl Drop for Lock {
    fn drop(&mut self) {
        unsafe {
            libc::flock(self.0.as_raw_fd(), libc::LOCK_UN);
        }
    }
}

pub fn valid_id(id: &str) -> bool {
    !id.is_empty() && id.len() <= 64 && id.chars().all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-')
}

pub fn new_id() -> String {
    format!("inc_{}", crate::store::new_version_id())
}

fn path_of(id: &str) -> Option<PathBuf> {
    if valid_id(id) {
        Some(dir().join(format!("{}.json", id)))
    } else {
        None
    }
}

pub fn load(id: &str) -> Option<Value> {
    let p = path_of(id)?;
    fs::read(p).ok().and_then(|b| serde_json::from_slice(&b).ok())
}

pub fn load_index() -> Vec<Value> {
    fs::read(index_path()).ok().and_then(|b| serde_json::from_slice::<Value>(&b).ok()).and_then(|v| v.get("incidents").and_then(|a| a.as_array()).cloned()).unwrap_or_default()
}

fn summary(inc: &Value) -> Value {
    json!({
        "id": inc["id"], "rule_id": inc["rule_id"], "kind": inc["kind"], "severity": inc["severity"], "title": inc["title"],
        "fired_at": inc["fired_at"], "resolved_at": inc["resolved_at"], "acknowledged": inc["acknowledged"],
        "updated_at": inc["updated_at"], "test": inc["test"], "key": inc["key"],
        "investigation_status": inc.pointer("/investigation/status").cloned().unwrap_or(Value::Null),
    })
}

fn write_locked(inc: &Value) -> RpcResult<()> {
    let id = inc.get("id").and_then(|x| x.as_str()).unwrap_or("");
    let p = path_of(id).ok_or_else(|| RpcError::invalid("invalid incident id"))?;
    util::write_atomic_simple(&p, &serde_json::to_vec_pretty(inc).unwrap_or_default()).map_err(|e| RpcError::io(&e, &p))?;
    let mut idx = load_index();
    let s = summary(inc);
    match idx.iter_mut().find(|e| e["id"] == inc["id"]) {
        Some(e) => *e = s,
        None => idx.push(s),
    }
    idx.sort_by_key(|e| e["fired_at"].as_i64().unwrap_or(0));
    // Prune the oldest resolved incidents beyond KEEP.
    if idx.len() > KEEP {
        let mut excess = idx.len() - KEEP;
        idx.retain(|e| {
            if excess > 0 && !e["resolved_at"].is_null() {
                excess -= 1;
                if let Some(p) = e["id"].as_str().and_then(path_of) {
                    let _ = fs::remove_file(p);
                }
                false
            } else {
                true
            }
        });
    }
    let ip = index_path();
    util::write_atomic_simple(&ip, json!({"incidents": idx}).to_string().as_bytes()).map_err(|e| RpcError::io(&e, &ip))
}

/// Create or overwrite an incident.
pub fn save(inc: &mut Value) -> RpcResult<()> {
    let _l = Lock::take()?;
    inc["updated_at"] = json!(util::now_s());
    write_locked(inc)
}

/// Read-modify-write under the lock. Returns the updated incident.
pub fn update(id: &str, f: impl FnOnce(&mut Value)) -> RpcResult<Value> {
    let _l = Lock::take()?;
    let mut inc = load(id).ok_or_else(|| RpcError::new("not_found", format!("incident {} not found", id)))?;
    f(&mut inc);
    inc["updated_at"] = json!(util::now_s());
    write_locked(&inc)?;
    Ok(inc)
}

/// Full incidents (newest first) matching the filters.
pub fn list(since: i64, open_only: bool, limit: usize) -> Vec<Value> {
    load_index()
        .iter()
        .rev()
        .filter(|e| e["fired_at"].as_i64().unwrap_or(0) >= since || (e["updated_at"].as_i64().unwrap_or(0) >= since))
        .filter(|e| !open_only || e["resolved_at"].is_null())
        .take(limit)
        .filter_map(|e| e["id"].as_str().and_then(load))
        .collect()
}

// ---------------------------------------------------------------------------
// RPC

pub fn rpc_list(_ctx: &Ctx, p: &Value) -> RpcResult<Reply> {
    let since = p_u64(p, "since").unwrap_or(0) as i64;
    let limit = p_u64(p, "limit").unwrap_or(50).clamp(1, KEEP as u64) as usize;
    let open_only = p_bool(p, "open_only").unwrap_or(false);
    rpc::ok(json!({"incidents": list(since, open_only, limit)}))
}

pub fn rpc_get(_ctx: &Ctx, p: &Value) -> RpcResult<Reply> {
    let id = p_req_str(p, "id")?;
    if !valid_id(id) {
        return Err(RpcError::invalid("invalid incident id"));
    }
    rpc::ok(load(id).ok_or_else(|| RpcError::new("not_found", format!("incident {} not found", id)))?)
}

pub fn rpc_ack(_ctx: &Ctx, p: &Value) -> RpcResult<Reply> {
    let id = p_req_str(p, "id")?;
    if !valid_id(id) {
        return Err(RpcError::invalid("invalid incident id"));
    }
    let ack = p_bool(p, "ack").unwrap_or(true);
    let by = util::current_user();
    rpc::ok(update(id, |inc| {
        inc["acknowledged"] = json!(ack);
        inc["acknowledged_at"] = if ack { json!(util::now_s()) } else { Value::Null };
        inc["acknowledged_by"] = if ack { json!(by) } else { Value::Null };
    })?)
}

pub fn rpc_investigate(ctx: &Ctx, p: &Value) -> RpcResult<Reply> {
    let id = p_req_str(p, "id")?;
    if !valid_id(id) || load(id).is_none() {
        return Err(RpcError::new("not_found", format!("incident {} not found", id)));
    }
    rpc::ok(crate::sentinel::investigate_now(id, &ctx.cancel)?)
}

/// Stream: emits `{"incident": {...}}` whenever an incident is created or updated.
pub fn rpc_watch(ctx: &Ctx, p: &Value) -> RpcResult<Reply> {
    let since = p_u64(p, "since").map(|s| s as i64);
    let mut seen: HashMap<String, i64> = HashMap::new();
    for e in load_index() {
        if let Some(id) = e["id"].as_str() {
            seen.insert(id.to_string(), e["updated_at"].as_i64().unwrap_or(0));
        }
    }
    ctx.start_stream();
    if let Some(s) = since {
        for e in load_index() {
            if e["updated_at"].as_i64().unwrap_or(0) >= s {
                if let Some(inc) = e["id"].as_str().and_then(load) {
                    if !ctx.emit(json!({"incident": inc})) {
                        return Ok(Reply::Streamed);
                    }
                }
            }
        }
    }
    let stamp = || fs::metadata(index_path()).ok().map(|m| (m.modified().ok(), m.len()));
    let mut last = stamp();
    while ctx.sleep(Duration::from_millis(1000)) {
        let now = stamp();
        if now == last {
            continue;
        }
        last = now;
        for e in load_index() {
            let Some(id) = e["id"].as_str() else { continue };
            let u = e["updated_at"].as_i64().unwrap_or(0);
            if seen.get(id).map_or(true, |&prev| u > prev) {
                seen.insert(id.to_string(), u);
                if let Some(inc) = load(id) {
                    if !ctx.emit(json!({"incident": inc})) {
                        return Ok(Reply::Streamed);
                    }
                }
            }
        }
    }
    Ok(Reply::Streamed)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn store_prune_and_update() {
        let _g = util::test_home();
        let _ = fs::remove_dir_all(dir());
        let mut ids = Vec::new();
        for i in 0..(KEEP + 3) {
            let id = new_id();
            let mut inc = json!({"id": id, "rule_id": "r", "fired_at": i as i64, "resolved_at": if i == 0 { Value::Null } else { json!(i + 1) }, "title": "t"});
            save(&mut inc).unwrap();
            ids.push(id);
        }
        let idx = load_index();
        assert_eq!(idx.len(), KEEP);
        // The open (oldest) incident survives pruning; the next oldest resolved ones go.
        assert!(load(&ids[0]).is_some());
        assert!(load(&ids[1]).is_none());
        let u = update(&ids[0], |v| v["acknowledged"] = json!(true)).unwrap();
        assert_eq!(u["acknowledged"], true);
        assert_eq!(list(0, true, 10).len(), 1);
        assert!(update("../x", |_| {}).is_err());
        let _ = fs::remove_dir_all(dir());
    }
}
