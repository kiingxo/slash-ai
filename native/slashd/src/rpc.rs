//! JSON-lines RPC server over stdin/stdout.
//!
//! * One reader (the main thread) parses requests and spawns a worker thread
//!   per request (bounded); `cancel` is handled inline.
//! * One writer thread owns stdout, so every output line is written atomically.
//! * Streams: the worker sends `{"id":n,"result":{"stream":n}}`, then
//!   `{"stream":n,"event":…}` lines, and finally `{"stream":n,"end":true}`.

use crate::log;
use crate::util::{RpcError, RpcResult};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::io::{self, BufRead, Write};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::mpsc::{sync_channel, Receiver, SyncSender};
use std::sync::{Arc, Mutex};
use std::time::Duration;

const MAX_INFLIGHT: usize = 64;
const MAX_LINE: usize = 160 * 1024 * 1024;

#[derive(Clone)]
pub struct Out {
    tx: SyncSender<Vec<u8>>,
}

impl Out {
    pub fn send(&self, v: &Value) -> bool {
        let mut line = serde_json::to_vec(v).unwrap_or_else(|_| b"{}".to_vec());
        line.push(b'\n');
        self.tx.send(line).is_ok()
    }
}

/// Per-request context handed to handlers.
pub struct Ctx {
    pub id: Value,
    out: Out,
    pub cancel: Arc<AtomicBool>,
    streaming: Arc<AtomicBool>,
}

pub enum Reply {
    Value(Value),
    /// The handler opened a stream; the framework emits the end line.
    Streamed,
}

impl Ctx {
    pub fn cancelled(&self) -> bool {
        self.cancel.load(Ordering::Relaxed)
    }
    /// A context for calling handlers in-process (MCP, sentinel). Stream
    /// output is discarded, so only non-streaming handlers should be used.
    pub fn local(cancel: Arc<AtomicBool>) -> Ctx {
        let (tx, _rx) = sync_channel::<Vec<u8>>(1);
        Ctx { id: Value::Null, out: Out { tx }, cancel, streaming: Arc::new(AtomicBool::new(false)) }
    }
    /// Begin a stream: sends `{"id":n,"result":{"stream":n}}`.
    pub fn start_stream(&self) {
        if !self.streaming.swap(true, Ordering::SeqCst) {
            self.out.send(&json!({"id": self.id, "result": {"stream": self.id}}));
        }
    }
    /// Emit a stream event. Returns false once the stream is cancelled / output closed.
    pub fn emit(&self, ev: Value) -> bool {
        if self.cancelled() {
            return false;
        }
        if !self.out.send(&json!({"stream": self.id, "event": ev})) {
            self.cancel.store(true, Ordering::Relaxed);
            return false;
        }
        true
    }
    /// Sleep up to `d`, returning early (false) if cancelled.
    pub fn sleep(&self, d: Duration) -> bool {
        let step = Duration::from_millis(50);
        let mut left = d;
        while left > Duration::ZERO {
            if self.cancelled() {
                return false;
            }
            let s = left.min(step);
            std::thread::sleep(s);
            left -= s;
        }
        !self.cancelled()
    }
}

pub type Handler = fn(&Ctx, &Value) -> RpcResult<Reply>;

pub fn method_table() -> Vec<(&'static str, Handler)> {
    use crate::*;
    vec![
        ("hello", sysinfo::rpc_hello as Handler),
        ("ping", |_, _| Ok(Reply::Value(json!({"pong": true, "ts": util::now_ms()})))),
        ("metrics.snapshot", metrics::rpc_snapshot),
        ("metrics.stream", metrics::rpc_stream),
        ("metrics.history", history::rpc_history),
        ("fs.stat", fsops::rpc_stat),
        ("fs.list", fsops::rpc_list),
        ("fs.read", fsops::rpc_read),
        ("fs.write", fsops::rpc_write),
        ("fs.delete", fsops::rpc_delete),
        ("fs.history", fsops::rpc_history),
        ("fs.restore", fsops::rpc_restore),
        ("fs.object", fsops::rpc_object),
        ("search", search::rpc_search),
        ("exec", exec::rpc_exec),
        ("exec.stream", exec::rpc_exec_stream),
        ("logs.tail", logs::rpc_tail),
        ("logs.patterns", logs::rpc_patterns),
        ("timeline", timeline::rpc_timeline),
        ("track.set", track::rpc_set),
        ("track.get", track::rpc_get),
        ("track.suggest", track::rpc_suggest),
        ("track.scan", track::rpc_scan),
        ("daemon.status", daemon::rpc_status),
        ("sentinel.status", sentinel::rpc_status),
        ("sentinel.validate", sentinel::rpc_validate),
        ("sentinel.test", sentinel::rpc_test),
        ("incidents.list", incidents::rpc_list),
        ("incidents.get", incidents::rpc_get),
        ("incidents.ack", incidents::rpc_ack),
        ("incidents.watch", incidents::rpc_watch),
        ("incidents.investigate", incidents::rpc_investigate),
    ]
}

/// Call a (non-streaming) method in-process.
pub fn call_local(method: &str, params: Value, cancel: Arc<AtomicBool>) -> RpcResult<Value> {
    let h = method_table().into_iter().find(|(n, _)| *n == method).map(|(_, h)| h).ok_or_else(|| RpcError::new("unknown_method", method.to_string()))?;
    let ctx = Ctx::local(cancel);
    match h(&ctx, &params)? {
        Reply::Value(v) => Ok(v),
        Reply::Streamed => Err(RpcError::new("internal", "streaming method called in-process")),
    }
}

pub fn capabilities() -> Vec<&'static str> {
    let mut v: Vec<&str> = method_table().into_iter().map(|(n, _)| n).collect();
    v.push("cancel");
    v
}

fn writer_loop(rx: Receiver<Vec<u8>>) {
    let stdout = io::stdout();
    let mut w = io::BufWriter::with_capacity(64 * 1024, stdout.lock());
    while let Ok(line) = rx.recv() {
        if w.write_all(&line).is_err() {
            return;
        }
        // Coalesce whatever is already queued, then flush once.
        let mut ok = true;
        while let Ok(more) = rx.try_recv() {
            if w.write_all(&more).is_err() {
                ok = false;
                break;
            }
        }
        if !ok || w.flush().is_err() {
            return;
        }
    }
    let _ = w.flush();
}

struct InflightGuard(Arc<AtomicUsize>);
impl Drop for InflightGuard {
    fn drop(&mut self) {
        self.0.fetch_sub(1, Ordering::SeqCst);
    }
}

pub fn serve() -> i32 {
    let (tx, rx) = sync_channel::<Vec<u8>>(1024);
    let out = Out { tx };
    let writer = std::thread::Builder::new().name("writer".into()).spawn(move || writer_loop(rx)).expect("spawn writer");

    let table: Arc<HashMap<&'static str, Handler>> = Arc::new(method_table().into_iter().collect());
    // request key -> (cancel flag, is-streaming flag)
    let cancels: Arc<Mutex<HashMap<String, (Arc<AtomicBool>, Arc<AtomicBool>)>>> = Arc::new(Mutex::new(HashMap::new()));
    let inflight = Arc::new(AtomicUsize::new(0));

    let stdin = io::stdin();
    let mut rd = io::BufReader::with_capacity(256 * 1024, stdin.lock());
    let mut buf: Vec<u8> = Vec::new();
    loop {
        buf.clear();
        match read_line_capped(&mut rd, &mut buf, MAX_LINE) {
            Ok(0) => break,
            Ok(_) => {}
            Err(e) => {
                if e.kind() == io::ErrorKind::InvalidData {
                    out.send(&json!({"id": null, "error": {"code": "too_large", "message": "request line too large"}}));
                    continue;
                }
                break;
            }
        }
        let line = trim_ascii(&buf);
        if line.is_empty() {
            continue;
        }
        let req: Value = match serde_json::from_slice(line) {
            Ok(v) => v,
            Err(e) => {
                out.send(&json!({"id": null, "error": {"code": "parse_error", "message": e.to_string()}}));
                continue;
            }
        };
        let id = req.get("id").cloned().unwrap_or(Value::Null);
        let method = req.get("method").and_then(|m| m.as_str()).unwrap_or("").to_string();
        let params = req.get("params").cloned().unwrap_or_else(|| json!({}));
        log!("request id={} method={}", id, method);

        if method == "cancel" {
            let target = params.get("stream").or_else(|| params.get("id")).map(key_of).unwrap_or_default();
            let found = match cancels.lock().unwrap().get(&target) {
                Some((flag, _)) => {
                    flag.store(true, Ordering::SeqCst);
                    true
                }
                None => false,
            };
            out.send(&json!({"id": id, "result": {"cancelled": found}}));
            continue;
        }
        let handler = match table.get(method.as_str()) {
            Some(h) => *h,
            None => {
                out.send(&json!({"id": id, "error": {"code": "unknown_method", "message": format!("unknown method '{}'", method)}}));
                continue;
            }
        };
        if inflight.load(Ordering::SeqCst) >= MAX_INFLIGHT {
            out.send(&json!({"id": id, "error": {"code": "busy", "message": "too many concurrent requests"}}));
            continue;
        }
        inflight.fetch_add(1, Ordering::SeqCst);
        let guard = InflightGuard(inflight.clone());
        let flag = Arc::new(AtomicBool::new(false));
        let streaming = Arc::new(AtomicBool::new(false));
        let key = key_of(&id);
        cancels.lock().unwrap().insert(key.clone(), (flag.clone(), streaming.clone()));
        let out2 = out.clone();
        let cancels2 = cancels.clone();
        let spawned = std::thread::Builder::new().name(method.clone()).stack_size(1024 * 1024).spawn(move || {
            let _g = guard;
            let ctx = Ctx { id: id.clone(), out: out2.clone(), cancel: flag, streaming };
            let res = handler(&ctx, &params);
            let streaming = ctx.streaming.load(Ordering::SeqCst);
            match (res, streaming) {
                (Ok(Reply::Value(v)), false) => {
                    out2.send(&json!({"id": id, "result": v}));
                }
                (Ok(_), true) | (Ok(Reply::Streamed), false) => {
                    if !streaming {
                        ctx.start_stream();
                    }
                    out2.send(&json!({"stream": id, "end": true}));
                }
                (Err(e), false) => {
                    out2.send(&json!({"id": id, "error": e.to_json()}));
                }
                (Err(e), true) => {
                    out2.send(&json!({"stream": id, "end": true, "error": e.to_json()}));
                }
            }
            cancels2.lock().unwrap().remove(&key);
        });
        if spawned.is_err() {
            out.send(&json!({"id": null, "error": {"code": "busy", "message": "could not spawn worker"}}));
        }
    }

    // stdin EOF: the client is gone (or done). Streams are cancelled at once;
    // plain requests get a grace period to finish and flush their response.
    let cancel_where = |only_streams: bool| {
        for (f, s) in cancels.lock().unwrap().values() {
            if !only_streams || s.load(Ordering::SeqCst) {
                f.store(true, Ordering::SeqCst);
            }
        }
    };
    let deadline = std::time::Instant::now() + Duration::from_secs(30);
    while inflight.load(Ordering::SeqCst) > 0 && std::time::Instant::now() < deadline {
        cancel_where(true);
        std::thread::sleep(Duration::from_millis(20));
    }
    cancel_where(false);
    for _ in 0..60 {
        if inflight.load(Ordering::SeqCst) == 0 {
            break;
        }
        std::thread::sleep(Duration::from_millis(25));
    }
    drop(out);
    if inflight.load(Ordering::SeqCst) == 0 {
        let _ = writer.join();
    }
    let _ = io::stdout().flush();
    0
}

fn key_of(v: &Value) -> String {
    match v {
        Value::String(s) => s.clone(),
        Value::Number(n) => n.to_string(),
        other => other.to_string(),
    }
}

pub(crate) fn trim_ascii(b: &[u8]) -> &[u8] {
    let mut s = 0;
    let mut e = b.len();
    while s < e && b[s].is_ascii_whitespace() {
        s += 1;
    }
    while e > s && b[e - 1].is_ascii_whitespace() {
        e -= 1;
    }
    &b[s..e]
}

/// read_until('\n') with a size cap; on overflow the rest of the line is discarded.
pub(crate) fn read_line_capped<R: BufRead>(r: &mut R, buf: &mut Vec<u8>, cap: usize) -> io::Result<usize> {
    let mut total = 0;
    let mut overflow = false;
    loop {
        let (done, used) = {
            let avail = match r.fill_buf() {
                Ok(a) => a,
                Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                Err(e) => return Err(e),
            };
            if avail.is_empty() {
                (true, 0)
            } else {
                match memchr::memchr(b'\n', avail) {
                    Some(i) => {
                        if !overflow {
                            buf.extend_from_slice(&avail[..=i]);
                        }
                        (true, i + 1)
                    }
                    None => {
                        if !overflow {
                            buf.extend_from_slice(avail);
                        }
                        (false, avail.len())
                    }
                }
            }
        };
        r.consume(used);
        total += used;
        if buf.len() > cap {
            overflow = true;
            buf.clear();
        }
        if done {
            if overflow {
                return Err(io::Error::new(io::ErrorKind::InvalidData, "line too long"));
            }
            return Ok(total);
        }
    }
}

/// Helper for handlers: wrap a JSON value.
pub fn ok(v: Value) -> RpcResult<Reply> {
    Ok(Reply::Value(v))
}

#[allow(dead_code)]
pub fn err<T>(code: &'static str, msg: impl Into<String>) -> RpcResult<T> {
    Err(RpcError::new(code, msg))
}
