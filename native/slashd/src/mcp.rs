//! `slashd mcp`: a Model Context Protocol server over stdio (newline-delimited
//! JSON-RPC 2.0) so AI coding agents can inspect this server.
//!
//! Dual-era: answers the stateless 2026-07-28 protocol (`server/discover`,
//! per-request `_meta` protocol version, `resultType` on every result) and
//! the legacy `initialize` handshake. Logs go to stderr only.
//!
//! Read-only by default; `--allow-writes` adds write_file / restore_version,
//! `--allow-exec` adds exec.

use crate::cmdpolicy;
use crate::redact::redact;
use crate::report;
use crate::rpc;
use crate::util::{self, RpcError};
use serde_json::{json, Map, Value};
use std::collections::HashMap;
use std::io::{BufReader, Write};
use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

pub const LATEST: &str = "2026-07-28";
pub const LEGACY_DEFAULT: &str = "2025-11-25";
pub const SUPPORTED: &[&str] = &["2026-07-28", "2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"];

const META_VERSION: &str = "io.modelcontextprotocol/protocolVersion";
const META_CAPS: &str = "io.modelcontextprotocol/clientCapabilities";
const MAX_TEXT: usize = 100 * 1024;
const MAX_INFLIGHT: usize = 16;

const INSTRUCTIONS: &str = "slashd runs on the server itself and exposes it to you. Start with server_overview, then timeline (what changed recently), log_patterns (what the logs are saying, clustered), incidents (what the sentinel has flagged, with any AI diagnosis) and metrics_history. Use search/read_file to inspect config and code. All tools are read-only unless the server was started with --allow-writes (write_file, restore_version: every write is versioned and can be undone) or --allow-exec (exec). Secret files are never returned.";

// ---------------------------------------------------------------------------
// Tool table

#[derive(Clone, Copy, PartialEq)]
enum Gate {
    Read,
    Write,
    Exec,
}

struct Tool {
    name: &'static str,
    title: &'static str,
    description: &'static str,
    gate: Gate,
    /// (name, type, required, description)
    params: &'static [(&'static str, &'static str, bool, &'static str)],
    destructive: bool,
    idempotent: bool,
    run: fn(&Map<String, Value>, &Arc<AtomicBool>) -> Result<String, String>,
}

const SOURCE_DESC: &str = "Log source: {\"kind\":\"journal\",\"unit\":\"nginx\"} (unit optional), {\"kind\":\"file\",\"path\":\"/var/log/nginx/error.log\"} or {\"kind\":\"docker\",\"container\":\"api\"}";

fn tools() -> Vec<Tool> {
    vec![
        Tool { name: "server_overview", title: "Server overview", description: "Host, OS, uptime, CPU/memory/disk/load right now, failed systemd units, containers and open sentinel incidents.", gate: Gate::Read, params: &[], destructive: false, idempotent: true, run: t_overview },
        Tool { name: "metrics_history", title: "Metrics history", description: "CPU, memory, load, root disk and network over the last N minutes (1-minute resolution, kept 7 days): a summary plus a downsampled table.", gate: Gate::Read, params: &[("minutes", "integer", false, "Window in minutes (default 60, max 10080)"), ("points", "integer", false, "Rows in the table (default 30, max 200)")], destructive: false, idempotent: true, run: t_metrics },
        Tool { name: "timeline", title: "Change timeline", description: "What happened on the server, newest last: deploys, package upgrades, config changes, service starts/stops/failures, OOM kills, container events, reboots, SSH logins.", gate: Gate::Read, params: &[("since_minutes", "integer", false, "Look back this many minutes (default 180)"), ("kinds", "array", false, "Only these kinds, e.g. [\"deploy\",\"service\",\"oom\",\"config\",\"package\",\"container\",\"login\",\"boot\"]"), ("limit", "integer", false, "Max events (default 100, max 1000)")], destructive: false, idempotent: true, run: t_timeline },
        Tool { name: "log_patterns", title: "Log patterns", description: "Cluster recent log lines into templates (Drain), with counts, first/last seen and an example, errors first. The fastest way to see what a log is saying.", gate: Gate::Read, params: &[("source", "object", true, SOURCE_DESC), ("lines", "integer", false, "Lines to analyse (default 5000)"), ("since_minutes", "integer", false, "Only lines from the last N minutes"), ("limit", "integer", false, "Max patterns (default 30)")], destructive: false, idempotent: true, run: t_patterns },
        Tool { name: "logs_tail", title: "Tail logs", description: "The last N lines of a log source (secrets redacted).", gate: Gate::Read, params: &[("source", "object", true, SOURCE_DESC), ("lines", "integer", false, "Lines (default 100, max 2000)")], destructive: false, idempotent: true, run: t_tail },
        Tool { name: "search", title: "Search files", description: "Regex (or fixed-string) search through files under a directory, like ripgrep. Skips binaries, .git and node_modules.", gate: Gate::Read, params: &[("pattern", "string", true, "Regex, or a literal with fixed=true"), ("root", "string", false, "Directory (default ~)"), ("glob", "string", false, "Only files matching this glob, e.g. *.conf"), ("fixed", "boolean", false, "Treat pattern as a literal"), ("ignore_case", "boolean", false, "Case-insensitive"), ("max_results", "integer", false, "Max matches (default 100, max 2000)")], destructive: false, idempotent: true, run: t_search },
        Tool { name: "read_file", title: "Read file", description: "Read a text file (up to 256 KiB per call; use offset for more). Returns its sha256, needed as expect_sha256 by write_file. Refuses secret files (.env, keys, credentials).", gate: Gate::Read, params: &[("path", "string", true, "Absolute path or ~/..."), ("offset", "integer", false, "Byte offset"), ("max_bytes", "integer", false, "Bytes to read (default 65536, max 262144)")], destructive: false, idempotent: true, run: t_read },
        Tool { name: "file_history", title: "File history", description: "slashd's version journal: every write made through slashd and every change detected in tracked config, newest first. Each entry's version_id can be restored.", gate: Gate::Read, params: &[("path", "string", false, "Only this file or directory"), ("limit", "integer", false, "Max entries (default 20, max 500)")], destructive: false, idempotent: true, run: t_history },
        Tool { name: "incidents", title: "Sentinel incidents", description: "Incidents opened by the slashd sentinel (threshold breaches, failed services, OOM kills, endpoint failures...). Without id: a list; with id: the full incident including the AI investigation.", gate: Gate::Read, params: &[("id", "string", false, "Incident id for full detail"), ("open_only", "boolean", false, "Only unresolved incidents"), ("limit", "integer", false, "Max incidents (default 20)")], destructive: false, idempotent: true, run: t_incidents },
        Tool { name: "write_file", title: "Write file", description: "Write a text file. Versioned: the previous content is kept and can be restored with restore_version. Pass the sha256 from read_file as expect_sha256 (\"\" to create a new file); the write fails if the file changed since.", gate: Gate::Write, params: &[("path", "string", true, "Absolute path or ~/..."), ("content", "string", true, "Full new content"), ("expect_sha256", "string", true, "sha256 from read_file, or \"\" for a new file"), ("reason", "string", true, "Why (recorded in the journal)")], destructive: true, idempotent: false, run: t_write },
        Tool { name: "restore_version", title: "Restore version", description: "Undo a change: restore a file to the content before (which=prev, default) or after (which=this) a journal entry from file_history. The restore is itself versioned.", gate: Gate::Write, params: &[("version_id", "string", true, "From file_history"), ("which", "string", false, "prev (default) or this"), ("reason", "string", true, "Why")], destructive: true, idempotent: false, run: t_restore },
        Tool { name: "exec", title: "Run command", description: "Run a shell command on the server (sh -c) as slashd's user. Output is capped and secrets are redacted.", gate: Gate::Exec, params: &[("cmd", "string", true, "Command line"), ("cwd", "string", false, "Working directory (default ~)"), ("timeout_s", "integer", false, "Timeout in seconds (default 60, max 600)")], destructive: true, idempotent: false, run: t_exec },
    ]
}

fn schema(t: &Tool) -> Value {
    if t.params.is_empty() {
        return json!({"type": "object", "additionalProperties": false});
    }
    let mut props = Map::new();
    let mut req = Vec::new();
    for (n, ty, r, d) in t.params {
        let mut p = json!({"type": ty, "description": d});
        if *ty == "array" {
            p["items"] = json!({"type": "string"});
        }
        props.insert(n.to_string(), p);
        if *r {
            req.push(*n);
        }
    }
    json!({"type": "object", "properties": props, "required": req, "additionalProperties": false})
}

fn tool_json(t: &Tool) -> Value {
    json!({
        "name": t.name, "title": t.title, "description": t.description, "inputSchema": schema(t),
        "annotations": {"title": t.title, "readOnlyHint": t.gate == Gate::Read, "destructiveHint": t.destructive, "idempotentHint": t.idempotent, "openWorldHint": t.gate == Gate::Exec},
    })
}

/// Validate arguments against the declared params: -32602 material.
fn check_args(t: &Tool, args: &Value) -> Result<Map<String, Value>, String> {
    let m = match args {
        Value::Null => Map::new(),
        Value::Object(m) => m.clone(),
        _ => return Err("arguments must be an object".into()),
    };
    for k in m.keys() {
        if !t.params.iter().any(|(n, ..)| n == k) {
            return Err(format!("unknown argument '{}' for {}", k, t.name));
        }
    }
    for (n, ty, req, _) in t.params {
        match m.get(*n) {
            None | Some(Value::Null) if *req => return Err(format!("missing required argument '{}'", n)),
            None | Some(Value::Null) => {}
            Some(v) => {
                let ok = match *ty {
                    "string" => v.is_string(),
                    "integer" => v.as_u64().is_some() || v.as_f64().map_or(false, |f| f >= 0.0 && f.fract() == 0.0),
                    "boolean" => v.is_boolean(),
                    "array" => v.as_array().map_or(false, |a| a.iter().all(|x| x.is_string())),
                    "object" => v.is_object(),
                    _ => true,
                };
                if !ok {
                    return Err(format!("argument '{}' must be {}", n, if *ty == "integer" { "a non-negative integer" } else { ty }));
                }
            }
        }
    }
    Ok(m)
}

// ---------------------------------------------------------------------------
// Tool implementations

fn call(method: &str, params: Value, cancel: &Arc<AtomicBool>) -> Result<Value, String> {
    rpc::call_local(method, params, cancel.clone()).map_err(|e| format!("{}: {}", e.code, e.message))
}

fn num(a: &Map<String, Value>, k: &str, def: u64, max: u64) -> u64 {
    a.get(k).and_then(|v| v.as_u64().or_else(|| v.as_f64().map(|f| f as u64))).unwrap_or(def).clamp(1, max)
}

fn s<'a>(a: &'a Map<String, Value>, k: &str) -> Option<&'a str> {
    a.get(k).and_then(|v| v.as_str())
}

fn t_overview(_a: &Map<String, Value>, c: &Arc<AtomicBool>) -> Result<String, String> {
    let hello = call("hello", json!({}), c)?;
    let snap = call("metrics.snapshot", json!({}), c)?;
    let mut out = report::overview(&hello, &snap);
    let open = crate::incidents::list(0, true, 20);
    if open.is_empty() {
        out.push_str("Open incidents: none\n");
    } else {
        out.push_str(&format!("Open incidents ({}):\n", open.len()));
        for i in &open {
            out.push_str(&format!("- {} [{}] {} (since {}, id {})\n", i["severity"].as_str().unwrap_or("?").to_uppercase(), i["kind"].as_str().unwrap_or(""), i["title"].as_str().unwrap_or(""), report::ago(i["fired_at"].as_i64().unwrap_or(0)), i["id"].as_str().unwrap_or("")));
        }
    }
    Ok(out)
}

fn t_metrics(a: &Map<String, Value>, _c: &Arc<AtomicBool>) -> Result<String, String> {
    let minutes = num(a, "minutes", 60, 10080) as i64;
    let points = num(a, "points", 30, 200) as usize;
    Ok(format!("{}\n{}", report::history_summary(minutes), report::history_table(minutes, points)))
}

fn t_timeline(a: &Map<String, Value>, c: &Arc<AtomicBool>) -> Result<String, String> {
    let limit = num(a, "limit", 100, 1000) as usize;
    let mut p = json!({"since_minutes": num(a, "since_minutes", 180, 129600), "limit": limit});
    if let Some(k) = a.get("kinds") {
        p["kinds"] = k.clone();
    }
    let v = call("timeline", p, c)?;
    Ok(redact(&report::timeline(v["events"].as_array().map(|x| x.as_slice()).unwrap_or(&[]), limit)))
}

fn t_patterns(a: &Map<String, Value>, c: &Arc<AtomicBool>) -> Result<String, String> {
    let limit = num(a, "limit", 30, 200) as usize;
    let mut p = json!({"source": a.get("source").cloned().unwrap_or(Value::Null), "lines": num(a, "lines", 5000, 200000), "limit": limit});
    if let Some(m) = a.get("since_minutes").and_then(|v| v.as_u64()) {
        p["since_minutes"] = json!(m);
    }
    let v = call("logs.patterns", p, c)?;
    Ok(redact(&report::patterns(&v, limit)))
}

fn t_tail(a: &Map<String, Value>, c: &Arc<AtomicBool>) -> Result<String, String> {
    let v = call("logs.tail", json!({"source": a.get("source").cloned().unwrap_or(Value::Null), "lines": num(a, "lines", 100, 2000)}), c)?;
    let lines: Vec<&str> = v["lines"].as_array().map(|a| a.iter().filter_map(|x| x.as_str()).collect()).unwrap_or_default();
    if lines.is_empty() {
        return Ok("(no lines)".into());
    }
    Ok(redact(&lines.join("\n")))
}

fn t_search(a: &Map<String, Value>, c: &Arc<AtomicBool>) -> Result<String, String> {
    let mut p = json!({"pattern": s(a, "pattern").unwrap_or(""), "root": s(a, "root").unwrap_or("~"), "max_results": num(a, "max_results", 100, 2000)});
    for k in ["glob", "fixed", "ignore_case"] {
        if let Some(v) = a.get(k) {
            p[k] = v.clone();
        }
    }
    let v = call("search", p, c)?;
    let ms = v["matches"].as_array().cloned().unwrap_or_default();
    let mut out = String::new();
    for m in &ms {
        let path = m["path"].as_str().unwrap_or("");
        if util::is_secret_path(Path::new(path)) {
            continue;
        }
        out.push_str(&format!("{}:{}: {}\n", path, m["line"], util::trunc_chars(m["text"].as_str().unwrap_or("").trim_end(), 300)));
    }
    out.push_str(&format!("({} match{}, {} files scanned{})", ms.len(), if ms.len() == 1 { "" } else { "es" }, v["files_scanned"], if v["truncated"] == true { "; truncated, narrow the search" } else { "" }));
    Ok(redact(&out))
}

fn refuse_secret(path: &str) -> Result<std::path::PathBuf, String> {
    let p = util::resolve_path(path).map_err(|e| e.message)?;
    let ps = p.to_string_lossy();
    if util::is_secret_path(&p) || cmdpolicy::sensitive_path(&ps) {
        return Err(format!("{} looks like a secret (keys, credentials, .env); slashd does not return it to agents", ps));
    }
    Ok(p)
}

fn t_read(a: &Map<String, Value>, c: &Arc<AtomicBool>) -> Result<String, String> {
    let p = refuse_secret(s(a, "path").unwrap_or(""))?;
    let offset = a.get("offset").and_then(|v| v.as_u64()).unwrap_or(0);
    let v = call("fs.read", json!({"path": p.to_string_lossy(), "offset": offset, "max_bytes": num(a, "max_bytes", 65536, 262144)}), c)?;
    let size = v["size"].as_u64().unwrap_or(0);
    let mut head = format!("{} ({}", v["path"].as_str().unwrap_or(""), report::bytes(size));
    if let Some(sha) = v["sha256"].as_str() {
        head.push_str(&format!(", sha256 {}", sha));
    }
    if v["truncated"] == true {
        head.push_str(&format!(", truncated: showing from byte {}; read again with a larger offset", offset));
    }
    head.push(')');
    match v["content"].as_str() {
        Some(t) => Ok(format!("{}\n{}", head, t)),
        None => Ok(format!("{}\n[binary file: content not shown]", head)),
    }
}

fn t_history(a: &Map<String, Value>, c: &Arc<AtomicBool>) -> Result<String, String> {
    let mut p = json!({"limit": num(a, "limit", 20, 500)});
    if let Some(path) = s(a, "path") {
        p["path"] = json!(path);
    }
    let v = call("fs.history", p, c)?;
    let es = v["entries"].as_array().cloned().unwrap_or_default();
    if es.is_empty() {
        return Ok("No versions recorded.".into());
    }
    let mut out = String::new();
    for e in &es {
        out.push_str(&format!(
            "{}  {} UTC  {:<7} {}{}{}\n",
            e["version_id"].as_str().unwrap_or(""),
            util::iso8601(e["ts"].as_i64().unwrap_or(0)),
            e["op"].as_str().unwrap_or(""),
            e["path"].as_str().unwrap_or(""),
            e["reason"].as_str().map(|r| format!("  — {}", r)).unwrap_or_default(),
            e["user"].as_str().map(|u| format!("  ({})", u)).unwrap_or_default(),
        ));
    }
    Ok(out)
}

fn t_incidents(a: &Map<String, Value>, _c: &Arc<AtomicBool>) -> Result<String, String> {
    if let Some(id) = s(a, "id") {
        let inc = crate::incidents::load(id).filter(|_| crate::incidents::valid_id(id)).ok_or_else(|| format!("incident {} not found", id))?;
        let mut out = format!(
            "{} [{}] {}\nid {} · rule {} · kind {} · fired {} UTC{}\nValue: {}\n{}\n",
            inc["severity"].as_str().unwrap_or("").to_uppercase(),
            if inc["resolved_at"].is_null() { "OPEN" } else { "RESOLVED" },
            inc["title"].as_str().unwrap_or(""),
            id,
            inc["rule_id"].as_str().unwrap_or(""),
            inc["kind"].as_str().unwrap_or(""),
            util::iso8601(inc["fired_at"].as_i64().unwrap_or(0)),
            inc["resolved_at"].as_i64().map(|t| format!(" · resolved {} UTC", util::iso8601(t))).unwrap_or_default(),
            inc["value"].as_str().unwrap_or("-"),
            inc["detail"].as_str().unwrap_or(""),
        );
        let inv = &inc["investigation"];
        match inv["status"].as_str() {
            Some("done") => out.push_str(&format!("\n{}\n", crate::sentinel::diagnosis_text(inv).unwrap_or_default())),
            Some("failed") => out.push_str(&format!("\nAI investigation failed: {}\n", inv["error"].as_str().unwrap_or("?"))),
            Some(st) => out.push_str(&format!("\nAI investigation: {}\n", st)),
            None => {}
        }
        return Ok(redact(&out));
    }
    let list = crate::incidents::list(0, a.get("open_only").and_then(|v| v.as_bool()).unwrap_or(false), num(a, "limit", 20, 200) as usize);
    if list.is_empty() {
        return Ok("No incidents.".into());
    }
    let mut out = String::new();
    for i in &list {
        out.push_str(&format!(
            "{}  {:<8} {:<8} {}  (fired {}{}; AI: {})\n",
            i["id"].as_str().unwrap_or(""),
            i["severity"].as_str().unwrap_or("").to_uppercase(),
            if i["resolved_at"].is_null() { "OPEN" } else { "resolved" },
            i["title"].as_str().unwrap_or(""),
            report::ago(i["fired_at"].as_i64().unwrap_or(0)),
            if i["acknowledged"] == true { ", acked" } else { "" },
            i.pointer("/investigation/status").and_then(|x| x.as_str()).unwrap_or("-"),
        ));
    }
    Ok(redact(&out))
}

fn guard_own_state(p: &Path) -> Result<(), String> {
    if p.starts_with(util::slash_dir()) {
        return Err("slashd's own state (~/.slash) cannot be changed through MCP".into());
    }
    Ok(())
}

fn t_write(a: &Map<String, Value>, c: &Arc<AtomicBool>) -> Result<String, String> {
    let p = refuse_secret(s(a, "path").unwrap_or(""))?;
    guard_own_state(&p)?;
    let reason = s(a, "reason").unwrap_or("").trim();
    if reason.is_empty() {
        return Err("reason must not be empty".into());
    }
    let v = call("fs.write", json!({"path": p.to_string_lossy(), "content": s(a, "content").unwrap_or(""), "expect_sha256": s(a, "expect_sha256").unwrap_or(""), "reason": format!("mcp: {}", reason)}), c)?;
    Ok(format!("Wrote {} (sha256 {}). Undo with restore_version version_id={}.", v["path"].as_str().unwrap_or(""), v["sha256"].as_str().unwrap_or("?"), v["version_id"].as_str().unwrap_or("?")))
}

fn t_restore(a: &Map<String, Value>, c: &Arc<AtomicBool>) -> Result<String, String> {
    let vid = s(a, "version_id").unwrap_or("");
    if let Some(e) = crate::store::Store::open_default().find(vid) {
        guard_own_state(Path::new(&e.path))?;
    }
    let v = call("fs.restore", json!({"version_id": vid, "which": s(a, "which").unwrap_or("prev"), "reason": format!("mcp: {}", s(a, "reason").unwrap_or(""))}), c)?;
    Ok(format!("{} {} → {}; new version {}", v["op"].as_str().unwrap_or(""), v["path"].as_str().unwrap_or(""), v["sha256"].as_str().unwrap_or("deleted"), v["version_id"].as_str().unwrap_or("-")))
}

fn t_exec(a: &Map<String, Value>, c: &Arc<AtomicBool>) -> Result<String, String> {
    let mut p = json!({"cmd": s(a, "cmd").unwrap_or(""), "timeout_ms": num(a, "timeout_s", 60, 600) * 1000});
    if let Some(cwd) = s(a, "cwd") {
        p["cwd"] = json!(cwd);
    }
    let v = call("exec", p, c)?;
    let mut out = String::new();
    let code = if v["timed_out"] == true { "timed out".to_string() } else { v["exit"].as_i64().map(|x| x.to_string()).or_else(|| v["signal"].as_i64().map(|s| format!("signal {}", s))).unwrap_or("?".into()) };
    out.push_str(&format!("exit: {}\n", code));
    for k in ["stdout", "stderr"] {
        let t = v[k].as_str().unwrap_or("");
        if !t.is_empty() {
            out.push_str(&format!("--- {}\n{}\n", k, t.trim_end()));
        }
    }
    Ok(redact(&out))
}

// ---------------------------------------------------------------------------
// Protocol

pub struct Server {
    pub allow_writes: bool,
    pub allow_exec: bool,
    cancels: Mutex<HashMap<String, Arc<AtomicBool>>>,
    inflight: AtomicUsize,
}

pub enum Action {
    None,
    Reply(Value),
    /// tools/call: run off the reader thread.
    Call { id: Value, tool: usize, args: Map<String, Value> },
}

fn err(id: &Value, code: i64, msg: impl Into<String>, data: Option<Value>) -> Value {
    let mut e = json!({"code": code, "message": msg.into()});
    if let Some(d) = data {
        e["data"] = d;
    }
    json!({"jsonrpc": "2.0", "id": id, "error": e})
}

fn ok(id: &Value, mut result: Value) -> Value {
    result["resultType"] = json!("complete");
    json!({"jsonrpc": "2.0", "id": id, "result": result})
}

fn id_key(id: &Value) -> String {
    id.to_string()
}

impl Server {
    pub fn new(allow_writes: bool, allow_exec: bool) -> Server {
        Server { allow_writes, allow_exec, cancels: Mutex::new(HashMap::new()), inflight: AtomicUsize::new(0) }
    }

    fn enabled(&self) -> Vec<Tool> {
        tools().into_iter().filter(|t| t.gate == Gate::Read || (t.gate == Gate::Write && self.allow_writes) || (t.gate == Gate::Exec && self.allow_exec)).collect()
    }

    fn server_info() -> Value {
        json!({"name": "slashd", "title": "Slash server agent", "version": util::VERSION})
    }

    /// Per-request protocol version check (stateless era). Requests without
    /// the _meta version are treated as legacy-session requests.
    fn check_version(id: &Value, params: &Value) -> Result<(), Value> {
        let meta = params.get("_meta");
        let Some(v) = meta.and_then(|m| m.get(META_VERSION)) else { return Ok(()) };
        let Some(v) = v.as_str() else { return Err(err(id, -32602, "_meta protocolVersion must be a string", None)) };
        if !SUPPORTED.contains(&v) {
            return Err(err(id, -32022, "Unsupported protocol version", Some(json!({"supported": SUPPORTED, "requested": v}))));
        }
        if v == LATEST && !meta.and_then(|m| m.get(META_CAPS)).map_or(false, |c| c.is_object()) {
            return Err(err(id, -32602, format!("missing _meta \"{}\"", META_CAPS), None));
        }
        Ok(())
    }

    /// Handle one parsed message.
    pub fn handle(&self, msg: Value) -> Action {
        let Value::Object(m) = &msg else {
            return Action::Reply(err(&Value::Null, -32600, if msg.is_array() { "batches are not supported" } else { "invalid request" }, None));
        };
        let method = m.get("method").and_then(|x| x.as_str());
        let params = m.get("params").cloned().unwrap_or(json!({}));
        let Some(id) = m.get("id") else {
            // Notification (or a stray response): never answered.
            if method == Some("notifications/cancelled") {
                if let Some(rid) = params.get("requestId") {
                    if let Some(f) = self.cancels.lock().unwrap_or_else(|e| e.into_inner()).get(&id_key(rid)) {
                        f.store(true, Ordering::SeqCst);
                    }
                }
            }
            return Action::None;
        };
        let Some(method) = method else {
            // A response to a server->client request; we never send any.
            return Action::None;
        };
        if !(id.is_string() || id.is_i64() || id.is_u64()) {
            return Action::Reply(err(&Value::Null, -32600, "id must be a string or an integer", None));
        }
        if m.get("jsonrpc").and_then(|v| v.as_str()) != Some("2.0") {
            return Action::Reply(err(id, -32600, "jsonrpc must be \"2.0\"", None));
        }
        if !params.is_object() {
            return Action::Reply(err(id, -32602, "params must be an object", None));
        }
        if method != "initialize" {
            if let Err(e) = Self::check_version(id, &params) {
                return Action::Reply(e);
            }
        }
        match method {
            "initialize" => {
                let req = params.get("protocolVersion").and_then(|v| v.as_str()).unwrap_or("");
                let v = if SUPPORTED.contains(&req) { req } else { LEGACY_DEFAULT };
                Action::Reply(ok(id, json!({"protocolVersion": v, "capabilities": {"tools": {"listChanged": false}}, "serverInfo": Self::server_info(), "instructions": INSTRUCTIONS})))
            }
            "server/discover" => Action::Reply(ok(
                id,
                json!({"supportedVersions": SUPPORTED, "capabilities": {"tools": {}}, "_meta": {"io.modelcontextprotocol/serverInfo": Self::server_info()}, "instructions": INSTRUCTIONS, "ttlMs": 3600000, "cacheScope": "public"}),
            )),
            "ping" => Action::Reply(ok(id, json!({}))),
            "tools/list" => Action::Reply(ok(id, json!({"tools": self.enabled().iter().map(tool_json).collect::<Vec<_>>()}))),
            "tools/call" => {
                let Some(name) = params.get("name").and_then(|v| v.as_str()) else {
                    return Action::Reply(err(id, -32602, "missing tool name", None));
                };
                let all = tools();
                let enabled = self.enabled();
                let Some(i) = all.iter().position(|t| t.name == name) else {
                    return Action::Reply(err(id, -32602, format!("Unknown tool: {}", name), None));
                };
                if !enabled.iter().any(|t| t.name == name) {
                    let flag = if all[i].gate == Gate::Exec { "--allow-exec" } else { "--allow-writes" };
                    return Action::Reply(err(id, -32602, format!("Tool {} is disabled; start `slashd mcp {}` to enable it", name, flag), None));
                }
                match check_args(&all[i], params.get("arguments").unwrap_or(&Value::Null)) {
                    Ok(args) => Action::Call { id: id.clone(), tool: i, args },
                    Err(e) => Action::Reply(err(id, -32602, e, None)),
                }
            }
            "notifications/initialized" => Action::None,
            _ => Action::Reply(err(id, -32601, format!("Method not found: {}", method), None)),
        }
    }

    /// Run a tool call; returns None when the request was cancelled.
    pub fn run_call(&self, id: &Value, tool: usize, args: &Map<String, Value>) -> Option<Value> {
        let all = tools();
        let t = &all[tool];
        let flag = Arc::new(AtomicBool::new(false));
        self.cancels.lock().unwrap_or_else(|e| e.into_inner()).insert(id_key(id), flag.clone());
        let t0 = std::time::Instant::now();
        let res = (t.run)(args, &flag);
        self.cancels.lock().unwrap_or_else(|e| e.into_inner()).remove(&id_key(id));
        crate::log!("mcp: {} {} in {} ms", t.name, if res.is_ok() { "ok" } else { "failed" }, t0.elapsed().as_millis());
        if flag.load(Ordering::SeqCst) {
            return None;
        }
        let (mut text, is_error) = match res {
            Ok(t) => (t, false),
            Err(e) => (e, true),
        };
        if text.len() > MAX_TEXT {
            let mut cut = MAX_TEXT;
            while !text.is_char_boundary(cut) {
                cut -= 1;
            }
            text.truncate(cut);
            text.push_str("\n[output truncated]");
        }
        Some(ok(id, json!({"content": [{"type": "text", "text": text}], "isError": is_error})))
    }
}

/// Process one raw line synchronously (used by tests).
#[cfg(test)]
fn handle_line(srv: &Server, line: &str) -> Option<Value> {
    match serde_json::from_str::<Value>(line) {
        Err(e) => Some(err(&Value::Null, -32700, format!("Parse error: {}", e), None)),
        Ok(v) => match srv.handle(v) {
            Action::None => None,
            Action::Reply(r) => Some(r),
            Action::Call { id, tool, args } => srv.run_call(&id, tool, &args),
        },
    }
}

fn write_line(out: &Mutex<std::io::Stdout>, v: &Value) {
    let mut line = serde_json::to_vec(v).unwrap_or_default();
    line.push(b'\n');
    let mut o = out.lock().unwrap_or_else(|e| e.into_inner());
    let _ = o.write_all(&line);
    let _ = o.flush();
}

fn serve(allow_writes: bool, allow_exec: bool) -> i32 {
    let srv = Arc::new(Server::new(allow_writes, allow_exec));
    let out = Arc::new(Mutex::new(std::io::stdout()));
    let mut r = BufReader::new(std::io::stdin().lock());
    let mut buf = Vec::new();
    crate::log!("mcp: serving (writes {}, exec {})", allow_writes, allow_exec);
    loop {
        buf.clear();
        match rpc::read_line_capped(&mut r, &mut buf, 16 << 20) {
            Ok(0) => break,
            Ok(_) => {}
            Err(e) => {
                write_line(&out, &err(&Value::Null, -32600, format!("request too large or unreadable: {}", e), None));
                continue;
            }
        }
        let line = rpc::trim_ascii(&buf);
        if line.is_empty() {
            continue;
        }
        let msg: Value = match serde_json::from_slice(line) {
            Ok(v) => v,
            Err(e) => {
                write_line(&out, &err(&Value::Null, -32700, format!("Parse error: {}", e), None));
                continue;
            }
        };
        match srv.handle(msg) {
            Action::None => {}
            Action::Reply(v) => write_line(&out, &v),
            Action::Call { id, tool, args } => {
                if srv.inflight.fetch_add(1, Ordering::SeqCst) >= MAX_INFLIGHT {
                    srv.inflight.fetch_sub(1, Ordering::SeqCst);
                    write_line(&out, &err(&id, -32000, "server busy: too many concurrent tool calls", None));
                    continue;
                }
                let (srv2, out2) = (srv.clone(), out.clone());
                let spawned = std::thread::Builder::new().name("mcp-call".into()).stack_size(2 << 20).spawn(move || {
                    if let Some(v) = srv2.run_call(&id, tool, &args) {
                        write_line(&out2, &v);
                    }
                    srv2.inflight.fetch_sub(1, Ordering::SeqCst);
                });
                if spawned.is_err() {
                    srv.inflight.fetch_sub(1, Ordering::SeqCst);
                }
            }
        }
    }
    // stdin closed: wait briefly for in-flight calls, then exit.
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
    while srv.inflight.load(Ordering::SeqCst) > 0 && std::time::Instant::now() < deadline {
        std::thread::sleep(std::time::Duration::from_millis(20));
    }
    0
}

// ---------------------------------------------------------------------------
// CLI

fn shell_quote(s: &str) -> String {
    if !s.is_empty() && s.chars().all(|c| c.is_ascii_alphanumeric() || "/._-+=:@".contains(c)) {
        s.to_string()
    } else {
        format!("'{}'", s.replace('\'', "'\\''"))
    }
}

pub fn print_config(client: &str, bin: &str, extra: &[String]) -> Result<String, RpcError> {
    let mut args = vec!["mcp".to_string()];
    args.extend(extra.iter().cloned());
    let argv_sh = args.iter().map(|a| shell_quote(a)).collect::<Vec<_>>().join(" ");
    let qbin = shell_quote(bin);
    let args_json = serde_json::to_string(&args).unwrap_or_default();
    let toml_args = args.iter().map(|a| format!("\"{}\"", a.replace('\\', "\\\\").replace('"', "\\\""))).collect::<Vec<_>>().join(", ");
    let ssh = format!("ssh -T user@this-server {} {}", bin, args.join(" "));
    Ok(match client {
        "claude" => format!(
            "# Claude Code (run on the machine where slashd runs):\nclaude mcp add --transport stdio --scope user slashd -- {qbin} {argv_sh}\n\n# Or from your laptop over SSH:\n# claude mcp add --transport stdio --scope user slashd -- {ssh}\n"
        ),
        "codex" => format!(
            "# Codex CLI:\ncodex mcp add slashd -- {qbin} {argv_sh}\n\n# or in ~/.codex/config.toml:\n[mcp_servers.slashd]\ncommand = \"{}\"\nargs = [{toml_args}]\nstartup_timeout_sec = 20\ntool_timeout_sec = 120\n",
            bin.replace('\\', "\\\\").replace('"', "\\\"")
        ),
        "gemini" => format!(
            "# Gemini CLI:\ngemini mcp add -s user slashd {qbin} {argv_sh}\n\n# or in ~/.gemini/settings.json:\n{}\n",
            serde_json::to_string_pretty(&json!({"mcpServers": {"slashd": {"command": bin, "args": serde_json::from_str::<Value>(&args_json).unwrap_or(json!(["mcp"])), "timeout": 30000}}})).unwrap_or_default()
        ),
        other => return Err(RpcError::invalid(format!("unknown client '{}': use claude, codex or gemini", other))),
    })
}

pub fn main(args: Vec<String>) -> i32 {
    let mut allow_writes = false;
    let mut allow_exec = false;
    let mut print: Option<String> = None;
    let mut it = args.iter();
    while let Some(a) = it.next() {
        match a.as_str() {
            "--allow-writes" => allow_writes = true,
            "--allow-exec" => allow_exec = true,
            "--print-config" => match it.next() {
                Some(c) => print = Some(c.clone()),
                None => {
                    eprintln!("slashd mcp: --print-config needs claude, codex or gemini");
                    return 2;
                }
            },
            s if s.starts_with("--print-config=") => print = Some(s["--print-config=".len()..].to_string()),
            other => {
                eprintln!("slashd mcp: unknown option {}\nusage: slashd mcp [--allow-writes] [--allow-exec] [--print-config claude|codex|gemini]", other);
                return 2;
            }
        }
    }
    if let Some(client) = print {
        let bin = std::env::current_exe().ok().and_then(|p| p.canonicalize().ok()).map(|p| p.to_string_lossy().into_owned()).unwrap_or_else(|| "slashd".into());
        let mut extra = Vec::new();
        if allow_writes {
            extra.push("--allow-writes".to_string());
        }
        if allow_exec {
            extra.push("--allow-exec".to_string());
        }
        return match print_config(&client, &bin, &extra) {
            Ok(s) => {
                print!("{}", s);
                0
            }
            Err(e) => {
                eprintln!("slashd mcp: {}", e.message);
                2
            }
        };
    }
    serve(allow_writes, allow_exec)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn meta() -> Value {
        json!({"io.modelcontextprotocol/protocolVersion": LATEST, "io.modelcontextprotocol/clientCapabilities": {}, "io.modelcontextprotocol/clientInfo": {"name": "t", "version": "1"}})
    }
    fn req(id: Value, method: &str, mut params: Value) -> String {
        if params.is_null() {
            params = json!({});
        }
        json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params}).to_string()
    }

    #[test]
    fn legacy_handshake() {
        let s = Server::new(false, false);
        let r = handle_line(&s, &req(json!(1), "initialize", json!({"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "c", "version": "1"}}))).unwrap();
        assert_eq!(r["id"], 1);
        assert_eq!(r["result"]["protocolVersion"], "2025-06-18");
        assert_eq!(r["result"]["capabilities"]["tools"]["listChanged"], false);
        assert_eq!(r["result"]["serverInfo"]["name"], "slashd");
        assert_eq!(r["result"]["resultType"], "complete");
        let r = handle_line(&s, &req(json!("a"), "initialize", json!({"protocolVersion": "1999-01-01"}))).unwrap();
        assert_eq!(r["result"]["protocolVersion"], LEGACY_DEFAULT);
        assert_eq!(r["id"], "a");
        assert!(handle_line(&s, r#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#).is_none());
        let r = handle_line(&s, &req(json!(2), "ping", Value::Null)).unwrap();
        assert_eq!(r["result"], json!({"resultType": "complete"}));
        // Legacy tools/list without _meta works.
        let r = handle_line(&s, &req(json!(3), "tools/list", Value::Null)).unwrap();
        let names: Vec<&str> = r["result"]["tools"].as_array().unwrap().iter().map(|t| t["name"].as_str().unwrap()).collect();
        assert!(names.contains(&"server_overview") && names.contains(&"incidents"));
        assert!(!names.contains(&"write_file") && !names.contains(&"exec"));
    }

    #[test]
    fn stateless_era() {
        let s = Server::new(true, true);
        let r = handle_line(&s, &req(json!(1), "server/discover", json!({"_meta": meta()}))).unwrap();
        let res = &r["result"];
        assert_eq!(res["resultType"], "complete");
        assert_eq!(res["supportedVersions"][0], LATEST);
        assert_eq!(res["capabilities"], json!({"tools": {}}));
        assert_eq!(res["_meta"]["io.modelcontextprotocol/serverInfo"]["name"], "slashd");
        assert_eq!(res["ttlMs"], 3600000);
        assert_eq!(res["cacheScope"], "public");
        let r = handle_line(&s, &req(json!(2), "tools/list", json!({"_meta": meta()}))).unwrap();
        let tools = r["result"]["tools"].as_array().unwrap();
        assert_eq!(tools.len(), 12);
        let re = regex::Regex::new(r"^[A-Za-z0-9_.-]{1,128}$").unwrap();
        for t in tools {
            assert!(re.is_match(t["name"].as_str().unwrap()));
            assert_eq!(t["inputSchema"]["type"], "object");
            assert_eq!(t["inputSchema"]["additionalProperties"], false);
        }
        let ov = tools.iter().find(|t| t["name"] == "server_overview").unwrap();
        assert_eq!(ov["inputSchema"], json!({"type": "object", "additionalProperties": false}));
        assert_eq!(ov["annotations"]["readOnlyHint"], true);
        let w = tools.iter().find(|t| t["name"] == "write_file").unwrap();
        assert_eq!(w["annotations"]["destructiveHint"], true);
        assert_eq!(w["annotations"]["readOnlyHint"], false);
        // Unsupported version.
        let r = handle_line(&s, &req(json!(3), "tools/list", json!({"_meta": {"io.modelcontextprotocol/protocolVersion": "2030-01-01", "io.modelcontextprotocol/clientCapabilities": {}}}))).unwrap();
        assert_eq!(r["error"]["code"], -32022);
        assert_eq!(r["error"]["data"]["requested"], "2030-01-01");
        assert_eq!(r["error"]["data"]["supported"][0], LATEST);
        // Missing client capabilities in the stateless era.
        let r = handle_line(&s, &req(json!(4), "tools/list", json!({"_meta": {"io.modelcontextprotocol/protocolVersion": LATEST}}))).unwrap();
        assert_eq!(r["error"]["code"], -32602);
    }

    #[test]
    fn errors_and_calls() {
        let _g = util::test_home();
        let s = Server::new(false, false);
        assert_eq!(handle_line(&s, "{nope").unwrap()["error"]["code"], -32700);
        assert_eq!(handle_line(&s, "[1,2]").unwrap()["error"]["code"], -32600);
        assert_eq!(handle_line(&s, &req(json!(1), "resources/list", json!({"_meta": meta()}))).unwrap()["error"]["code"], -32601);
        assert_eq!(handle_line(&s, &req(json!(1.5), "ping", Value::Null)).unwrap()["error"]["code"], -32600);
        let call = |id: i64, name: &str, args: Value| handle_line(&s, &req(json!(id), "tools/call", json!({"_meta": meta(), "name": name, "arguments": args}))).unwrap();
        assert_eq!(call(2, "nope", json!({}))["error"]["code"], -32602);
        assert_eq!(call(3, "exec", json!({"cmd": "id"}))["error"]["code"], -32602, "exec disabled");
        assert_eq!(call(4, "read_file", json!({}))["error"]["code"], -32602, "missing arg");
        assert_eq!(call(5, "read_file", json!({"path": "/etc/hosts", "bogus": 1}))["error"]["code"], -32602, "unknown arg");
        assert_eq!(call(6, "metrics_history", json!({"minutes": "x"}))["error"]["code"], -32602, "bad type");
        // Tool-level failure: isError result, not a protocol error.
        let r = call(7, "read_file", json!({"path": "/nonexistent/slashd-test"}));
        assert_eq!(r["result"]["isError"], true);
        assert_eq!(r["result"]["resultType"], "complete");
        let r = call(8, "read_file", json!({"path": "~/.ssh/id_ed25519"}));
        assert_eq!(r["result"]["isError"], true);
        assert!(r["result"]["content"][0]["text"].as_str().unwrap().contains("secret"));
        // A real read.
        let f = util::slash_dir().join("mcp-test.txt");
        std::fs::write(&f, "hello\n").unwrap();
        let r = call(9, "read_file", json!({"path": f.to_string_lossy()}));
        let t = r["result"]["content"][0]["text"].as_str().unwrap();
        assert_eq!(r["result"]["isError"], false, "{}", t);
        assert!(t.contains("hello") && t.contains("sha256 "));
        let r = call(10, "incidents", json!({}));
        assert_eq!(r["result"]["isError"], false);
        let r = call(11, "server_overview", Value::Null);
        assert_eq!(r["result"]["isError"], false, "{}", r);
    }

    #[test]
    fn writes_are_versioned_and_guarded() {
        let _g = util::test_home();
        let s = Server::new(true, false);
        let call = |id: i64, name: &str, args: Value| handle_line(&s, &req(json!(id), "tools/call", json!({"name": name, "arguments": args}))).unwrap();
        let d = std::env::temp_dir().join(format!("slashd-mcp-w-{}", std::process::id()));
        std::fs::create_dir_all(&d).unwrap();
        let f = d.join("app.conf");
        let r = call(1, "write_file", json!({"path": f.to_string_lossy(), "content": "a=1\n", "expect_sha256": "", "reason": "create"}));
        let t = r["result"]["content"][0]["text"].as_str().unwrap().to_string();
        assert_eq!(r["result"]["isError"], false, "{}", t);
        assert_eq!(std::fs::read_to_string(&f).unwrap(), "a=1\n");
        // Stale sha: conflict.
        let r = call(2, "write_file", json!({"path": f.to_string_lossy(), "content": "a=2\n", "expect_sha256": "00", "reason": "x"}));
        assert_eq!(r["result"]["isError"], true);
        let r = call(3, "write_file", json!({"path": util::slash_dir().join("sentinel.json").to_string_lossy(), "content": "{}", "expect_sha256": "", "reason": "x"}));
        assert_eq!(r["result"]["isError"], true);
        let r = call(4, "file_history", json!({"path": f.to_string_lossy()}));
        assert!(r["result"]["content"][0]["text"].as_str().unwrap().contains("app.conf"));
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn cancellation_notification_is_silent() {
        let s = Server::new(false, false);
        assert!(handle_line(&s, r#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":5}}"#).is_none());
        assert!(handle_line(&s, r#"{"jsonrpc":"2.0","id":9,"result":{}}"#).is_none());
    }

    #[test]
    fn print_configs() {
        let c = print_config("claude", "/usr/local/bin/slashd", &[]).unwrap();
        assert!(c.contains("claude mcp add --transport stdio --scope user slashd -- /usr/local/bin/slashd mcp"));
        let c = print_config("codex", "/opt/slash dir/slashd", &["--allow-writes".into()]).unwrap();
        assert!(c.contains("codex mcp add slashd -- '/opt/slash dir/slashd' mcp --allow-writes"));
        assert!(c.contains("[mcp_servers.slashd]") && c.contains("args = [\"mcp\", \"--allow-writes\"]") && c.contains("tool_timeout_sec"));
        let g = print_config("gemini", "/usr/local/bin/slashd", &[]).unwrap();
        assert!(g.contains("gemini mcp add -s user slashd /usr/local/bin/slashd mcp"));
        assert!(g.contains("\"timeout\": 30000"));
        assert!(print_config("x", "b", &[]).is_err());
    }
}
