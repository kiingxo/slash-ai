//! Command execution via /bin/sh -c, buffered or streamed.

use crate::rpc::{self, Ctx, Reply};
use crate::util::{self, p_req_str, p_str, p_u64, RpcError, RpcResult};
use serde_json::{json, Value};
use std::io::{Read, Write};
use std::process::{Child, Command, Stdio};
use std::sync::mpsc::{channel, RecvTimeoutError};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

const CAP_HALF: usize = 512 * 1024;

/// Keeps the first and last CAP_HALF bytes of a stream.
#[derive(Default)]
pub struct HeadTail {
    head: Vec<u8>,
    tail: Vec<u8>,
    pub total: usize,
}

impl HeadTail {
    pub fn push(&mut self, mut b: &[u8]) {
        self.total += b.len();
        if self.head.len() < CAP_HALF {
            let n = (CAP_HALF - self.head.len()).min(b.len());
            self.head.extend_from_slice(&b[..n]);
            b = &b[n..];
        }
        if !b.is_empty() {
            self.tail.extend_from_slice(b);
            if self.tail.len() > 2 * CAP_HALF {
                let cut = self.tail.len() - CAP_HALF;
                self.tail.drain(..cut);
            }
        }
    }
    pub fn truncated(&self) -> bool {
        self.total > self.head.len() + self.tail.len().min(CAP_HALF)
    }
    pub fn finish(&self) -> String {
        let tail = if self.tail.len() > CAP_HALF { &self.tail[self.tail.len() - CAP_HALF..] } else { &self.tail[..] };
        if self.truncated() {
            let omitted = self.total - self.head.len() - tail.len();
            format!("{}\n… [{} bytes omitted] …\n{}", String::from_utf8_lossy(&self.head), omitted, String::from_utf8_lossy(tail))
        } else {
            let mut all = self.head.clone();
            all.extend_from_slice(tail);
            String::from_utf8_lossy(&all).into_owned()
        }
    }
}

fn spawn(p: &Value) -> RpcResult<(Child, Option<String>)> {
    let cmd = p_req_str(p, "cmd")?;
    let mut c = Command::new("/bin/sh");
    c.arg("-c").arg(cmd);
    if let Some(cwd) = p_str(p, "cwd") {
        let d = util::resolve_path(cwd)?;
        if !d.is_dir() {
            return Err(RpcError::new("not_found", format!("cwd {} is not a directory", d.display())));
        }
        c.current_dir(d);
    } else {
        let h = util::home_dir();
        c.current_dir(if h.is_dir() { h } else { std::path::PathBuf::from("/") });
    }
    if let Some(env) = p.get("env").and_then(|e| e.as_object()) {
        for (k, v) in env {
            if k.is_empty() || k.contains('=') || k.contains('\0') {
                continue;
            }
            match v {
                Value::String(s) => {
                    c.env(k, s);
                }
                Value::Null => {
                    c.env_remove(k);
                }
                other => {
                    c.env(k, other.to_string());
                }
            }
        }
    }
    let stdin = p_str(p, "stdin").map(String::from);
    c.stdin(if stdin.is_some() { Stdio::piped() } else { Stdio::null() });
    c.stdout(Stdio::piped()).stderr(Stdio::piped());
    use std::os::unix::process::CommandExt;
    c.process_group(0);
    let child = c.spawn().map_err(|e| RpcError::new(if e.kind() == std::io::ErrorKind::NotFound { "not_found" } else { "spawn_failed" }, format!("spawn /bin/sh: {}", e)))?;
    Ok((child, stdin))
}

fn feed_stdin(child: &mut Child, stdin: Option<String>) {
    if let (Some(mut w), Some(data)) = (child.stdin.take(), stdin) {
        std::thread::spawn(move || {
            let _ = w.write_all(data.as_bytes());
        });
    }
}

/// Terminate the process group: SIGTERM, then SIGKILL after a grace period.
fn terminate(child: &mut Child) {
    let pid = child.id() as i32;
    unsafe {
        libc::kill(-pid, libc::SIGTERM);
    }
    let t = Instant::now();
    while t.elapsed() < Duration::from_millis(1500) {
        if let Ok(Some(_)) = child.try_wait() {
            // Leader exited; still make sure the rest of the group is gone.
            util::kill_group(pid);
            return;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    util::kill_group(pid);
    let _ = child.wait();
}

fn exit_json(status: Option<std::process::ExitStatus>) -> (Value, Value) {
    use std::os::unix::process::ExitStatusExt;
    match status {
        Some(s) => (json!(s.code().or_else(|| s.signal().map(|sig| 128 + sig))), json!(s.signal())),
        None => (Value::Null, Value::Null),
    }
}

pub fn rpc_exec(ctx: &Ctx, p: &Value) -> RpcResult<Reply> {
    let timeout = Duration::from_millis(p_u64(p, "timeout_ms").unwrap_or(120_000).clamp(100, 86_400_000));
    let t0 = Instant::now();
    let (mut child, stdin) = spawn(p)?;
    feed_stdin(&mut child, stdin);
    let out = Arc::new(Mutex::new(HeadTail::default()));
    let err = Arc::new(Mutex::new(HeadTail::default()));
    let (done_tx, done_rx) = channel::<()>();
    for (pipe, buf) in [(child.stdout.take().map(|s| Box::new(s) as Box<dyn Read + Send>), out.clone()), (child.stderr.take().map(|s| Box::new(s) as Box<dyn Read + Send>), err.clone())] {
        let tx = done_tx.clone();
        if let Some(mut r) = pipe {
            std::thread::spawn(move || {
                let mut b = [0u8; 32 * 1024];
                loop {
                    match r.read(&mut b) {
                        Ok(0) => break,
                        Ok(n) => buf.lock().unwrap().push(&b[..n]),
                        Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                        Err(_) => break,
                    }
                }
                let _ = tx.send(());
            });
        } else {
            let _ = tx.send(());
        }
    }
    drop(done_tx);
    let mut timed_out = false;
    let mut cancelled = false;
    let mut sleep = 1u64;
    let status = loop {
        match child.try_wait() {
            Ok(Some(s)) => break Some(s),
            Ok(None) => {}
            Err(_) => break None,
        }
        if t0.elapsed() >= timeout {
            timed_out = true;
            terminate(&mut child);
            break child.try_wait().ok().flatten();
        }
        if ctx.cancelled() {
            cancelled = true;
            terminate(&mut child);
            break child.try_wait().ok().flatten();
        }
        std::thread::sleep(Duration::from_millis(sleep));
        sleep = (sleep + 1).min(15);
    };
    // Wait briefly for pipes to drain. Background children may hold them open;
    // in that case return what we have.
    let deadline = Instant::now() + Duration::from_millis(300);
    for _ in 0..2 {
        let left = deadline.saturating_duration_since(Instant::now());
        if done_rx.recv_timeout(left).is_err() {
            break;
        }
    }
    let (exit, signal) = exit_json(status);
    let o = out.lock().unwrap();
    let e = err.lock().unwrap();
    rpc::ok(json!({
        "exit": exit,
        "signal": signal,
        "stdout": o.finish(),
        "stderr": e.finish(),
        "elapsed_ms": t0.elapsed().as_millis() as u64,
        "timed_out": timed_out,
        "cancelled": cancelled,
        "truncated": o.truncated() || e.truncated(),
    }))
}

/// Split off a valid UTF-8 prefix, keeping an incomplete trailing sequence for later.
fn take_utf8(pending: &mut Vec<u8>, final_: bool) -> String {
    match std::str::from_utf8(pending) {
        Ok(s) => {
            let s = s.to_string();
            pending.clear();
            s
        }
        Err(e) => {
            let keep_tail = !final_ && e.error_len().is_none() && pending.len() - e.valid_up_to() < 4;
            if keep_tail {
                let rest = pending.split_off(e.valid_up_to());
                let s = String::from_utf8_lossy(pending).into_owned();
                *pending = rest;
                s
            } else {
                let s = String::from_utf8_lossy(pending).into_owned();
                pending.clear();
                s
            }
        }
    }
}

pub fn rpc_exec_stream(ctx: &Ctx, p: &Value) -> RpcResult<Reply> {
    let timeout_ms = p_u64(p, "timeout_ms").unwrap_or(0);
    let timeout = if timeout_ms == 0 { None } else { Some(Duration::from_millis(timeout_ms.max(100))) };
    let t0 = Instant::now();
    let (mut child, stdin) = spawn(p)?;
    feed_stdin(&mut child, stdin);
    ctx.start_stream();
    let (tx, rx) = channel::<(u8, Option<Vec<u8>>)>();
    for (fd, pipe) in [(0u8, child.stdout.take().map(|s| Box::new(s) as Box<dyn Read + Send>)), (1u8, child.stderr.take().map(|s| Box::new(s) as Box<dyn Read + Send>))] {
        let tx = tx.clone();
        match pipe {
            Some(mut r) => {
                std::thread::spawn(move || {
                    let mut b = vec![0u8; 16 * 1024];
                    loop {
                        match r.read(&mut b) {
                            Ok(0) => break,
                            Ok(n) => {
                                if tx.send((fd, Some(b[..n].to_vec()))).is_err() {
                                    return;
                                }
                            }
                            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                            Err(_) => break,
                        }
                    }
                    let _ = tx.send((fd, None));
                });
            }
            None => {
                let _ = tx.send((fd, None));
            }
        }
    }
    drop(tx);
    let mut pending: [Vec<u8>; 2] = [Vec::new(), Vec::new()];
    let mut open = 2;
    let mut status = None;
    let mut timed_out = false;
    let mut exited_at: Option<Instant> = None;
    let names = ["out", "err"];
    loop {
        if status.is_none() {
            if let Ok(Some(s)) = child.try_wait() {
                status = Some(s);
                exited_at = Some(Instant::now());
            }
        }
        if ctx.cancelled() {
            terminate(&mut child);
            return Ok(Reply::Streamed);
        }
        if let Some(t) = timeout {
            if status.is_none() && t0.elapsed() >= t {
                timed_out = true;
                terminate(&mut child);
                status = child.try_wait().ok().flatten();
                exited_at = Some(Instant::now());
            }
        }
        if open == 0 {
            if status.is_none() {
                status = child.wait().ok();
            }
            break;
        }
        if let Some(at) = exited_at {
            if at.elapsed() > Duration::from_millis(300) {
                break; // background children holding the pipes
            }
        }
        match rx.recv_timeout(Duration::from_millis(50)) {
            Ok((fd, Some(data))) => {
                let i = fd as usize;
                pending[i].extend_from_slice(&data);
                // Coalesce anything else already queued for this fd.
                let s = take_utf8(&mut pending[i], false);
                if !s.is_empty() && !ctx.emit(json!({"fd": names[i], "data": s})) {
                    terminate(&mut child);
                    return Ok(Reply::Streamed);
                }
            }
            Ok((fd, None)) => {
                open -= 1;
                let i = fd as usize;
                let s = take_utf8(&mut pending[i], true);
                if !s.is_empty() {
                    ctx.emit(json!({"fd": names[i], "data": s}));
                }
            }
            Err(RecvTimeoutError::Timeout) => {}
            Err(RecvTimeoutError::Disconnected) => open = 0,
        }
    }
    let (exit, signal) = exit_json(status);
    ctx.emit(json!({"exit": exit, "signal": signal, "elapsed_ms": t0.elapsed().as_millis() as u64, "timed_out": timed_out}));
    Ok(Reply::Streamed)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn head_tail() {
        let mut h = HeadTail::default();
        h.push(b"hello");
        assert_eq!(h.finish(), "hello");
        assert!(!h.truncated());
        let mut h = HeadTail::default();
        let big = vec![b'a'; CAP_HALF];
        h.push(&big);
        h.push(&vec![b'b'; CAP_HALF]);
        assert!(!h.truncated());
        h.push(&vec![b'c'; 10]);
        assert!(h.truncated());
        let s = h.finish();
        assert!(s.starts_with('a'));
        assert!(s.ends_with("cccccccccc"));
        assert!(s.contains("[10 bytes omitted]"));
    }

    #[test]
    fn utf8_split() {
        let mut p = "héllo".as_bytes()[..2].to_vec(); // 'h' + first byte of 'é'
        assert_eq!(take_utf8(&mut p, false), "h");
        assert_eq!(p.len(), 1);
        p.extend_from_slice(&"héllo".as_bytes()[2..]);
        assert_eq!(take_utf8(&mut p, false), "éllo");
    }
}
