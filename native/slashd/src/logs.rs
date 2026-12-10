//! Log sources (file, journald, docker): tail, follow and pattern mining.

use crate::docker;
use crate::drain::{self, Drain, Level};
use crate::rpc::{self, Ctx, Reply};
use crate::util::{self, p_u64, RpcError, RpcResult};
use serde_json::{json, Value};
use std::fs::File;
use std::io::{BufRead, BufReader, Read, Seek, SeekFrom};
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::mpsc::{channel, Receiver, RecvTimeoutError};
use std::time::{Duration, Instant};

const MAX_LINE: usize = 8 * 1024;

#[derive(Debug, Clone)]
pub enum Source {
    File(PathBuf),
    Journal(Option<String>),
    Docker(String),
}

pub fn parse_source(v: Option<&Value>) -> RpcResult<Source> {
    let v = v.ok_or_else(|| RpcError::invalid("missing 'source'"))?;
    let kind = v.get("kind").and_then(|k| k.as_str()).unwrap_or("");
    match kind {
        "file" => {
            let p = v.get("path").and_then(|p| p.as_str()).ok_or_else(|| RpcError::invalid("source.path required"))?;
            Ok(Source::File(util::resolve_path(p)?))
        }
        "journal" => {
            let unit = v.get("unit").and_then(|u| u.as_str()).filter(|s| !s.is_empty()).map(String::from);
            if let Some(u) = &unit {
                if u.starts_with('-') || !u.chars().all(|c| c.is_ascii_alphanumeric() || "@._:-\\".contains(c)) {
                    return Err(RpcError::invalid("invalid unit name"));
                }
            }
            Ok(Source::Journal(unit))
        }
        "docker" => {
            let c = v.get("container").and_then(|c| c.as_str()).ok_or_else(|| RpcError::invalid("source.container required"))?;
            Ok(Source::Docker(docker::safe_ref(c).ok_or_else(|| RpcError::invalid("invalid container reference"))?))
        }
        _ => Err(RpcError::invalid("source.kind must be file, journal or docker")),
    }
}

fn clip(mut s: String) -> String {
    if s.ends_with('\n') {
        s.pop();
    }
    if s.ends_with('\r') {
        s.pop();
    }
    if s.len() > MAX_LINE {
        s = util::trunc_chars(&s, MAX_LINE);
    }
    s
}

fn split_lines(data: &[u8]) -> Vec<String> {
    data.split(|&b| b == b'\n').map(|l| clip(String::from_utf8_lossy(l).into_owned())).collect()
}

// ---------------------------------------------------------------------------
// File

/// Last `n` lines of a file, reading backwards in blocks. Returns (lines, end offset).
pub fn tail_file(path: &Path, n: usize) -> RpcResult<(Vec<String>, u64)> {
    let mut f = File::open(path).map_err(|e| RpcError::io(&e, path))?;
    let md = f.metadata().map_err(|e| RpcError::io(&e, path))?;
    if md.is_dir() {
        return Err(RpcError::new("is_directory", format!("{} is a directory", path.display())));
    }
    if path.extension().map_or(false, |e| e == "gz") {
        let mut data = Vec::new();
        flate2::read::GzDecoder::new(f).take(256 * 1024 * 1024).read_to_end(&mut data).map_err(|e| RpcError::io(&e, path))?;
        let mut lines = split_lines(&data);
        if lines.last().map_or(false, |l| l.is_empty()) {
            lines.pop();
        }
        let start = lines.len().saturating_sub(n);
        return Ok((lines.split_off(start), md.len()));
    }
    let size = md.len();
    if size == 0 || !md.is_file() {
        // Pipes / proc files: read forward with a cap.
        let mut data = Vec::new();
        f.take(16 * 1024 * 1024).read_to_end(&mut data).map_err(|e| RpcError::io(&e, path))?;
        let mut lines = split_lines(&data);
        if lines.last().map_or(false, |l| l.is_empty()) {
            lines.pop();
        }
        let start = lines.len().saturating_sub(n);
        return Ok((lines.split_off(start), size));
    }
    let mut pos = size;
    let mut buf: Vec<u8> = Vec::new();
    let block = 64 * 1024u64;
    let cap = 64 * 1024 * 1024usize;
    loop {
        let newlines = memchr::memchr_iter(b'\n', &buf).count();
        // Need n+1 newlines (the trailing one ends the last line).
        if newlines > n || pos == 0 || buf.len() >= cap {
            break;
        }
        let read = block.min(pos);
        pos -= read;
        f.seek(SeekFrom::Start(pos)).map_err(|e| RpcError::io(&e, path))?;
        let mut chunk = vec![0u8; read as usize];
        f.read_exact(&mut chunk).map_err(|e| RpcError::io(&e, path))?;
        chunk.extend_from_slice(&buf);
        buf = chunk;
    }
    let mut lines = split_lines(&buf);
    if lines.last().map_or(false, |l| l.is_empty()) {
        lines.pop();
    }
    let start = lines.len().saturating_sub(n);
    Ok((lines.split_off(start), size))
}

/// Read everything after `pos` from `f`, appending complete lines to `lines`.
fn drain_new(f: &mut File, pos: &mut u64, partial: &mut Vec<u8>, lines: &mut Vec<String>, buf: &mut [u8]) {
    if f.seek(SeekFrom::Start(*pos)).is_err() {
        return;
    }
    loop {
        match f.read(buf) {
            Ok(0) => break,
            Ok(k) => {
                *pos += k as u64;
                partial.extend_from_slice(&buf[..k]);
                while let Some(i) = memchr::memchr(b'\n', partial) {
                    let line: Vec<u8> = partial.drain(..=i).collect();
                    lines.push(clip(String::from_utf8_lossy(&line).into_owned()));
                }
                if partial.len() > MAX_LINE * 4 {
                    lines.push(clip(String::from_utf8_lossy(partial).into_owned()));
                    partial.clear();
                }
                if lines.len() >= 5000 {
                    break;
                }
            }
            Err(_) => break,
        }
    }
}

fn follow_file(ctx: &Ctx, path: &Path, mut pos: u64) -> RpcResult<()> {
    let mut f = File::open(path).ok();
    let mut ino = f.as_ref().and_then(|f| f.metadata().ok()).map(|m| m.ino()).unwrap_or(0);
    let mut partial: Vec<u8> = Vec::new();
    let mut buf = vec![0u8; 64 * 1024];
    while ctx.sleep(Duration::from_millis(250)) {
        let mut lines = Vec::new();
        // 1. Whatever was appended to the file we have open (even if it was just rotated away).
        if let Some(file) = f.as_mut() {
            let len = file.metadata().map(|m| m.len()).unwrap_or(pos);
            if len < pos {
                pos = 0; // truncated in place (copytruncate)
                partial.clear();
            }
            drain_new(file, &mut pos, &mut partial, &mut lines, &mut buf);
        }
        // 2. Rotation: the path now names a different file → switch and read it from the start.
        match std::fs::metadata(path) {
            Ok(md) if f.is_none() || md.ino() != ino => {
                if let Ok(mut nf) = File::open(path) {
                    if !partial.is_empty() {
                        lines.push(clip(String::from_utf8_lossy(&partial).into_owned()));
                        partial.clear();
                    }
                    ino = md.ino();
                    pos = 0;
                    drain_new(&mut nf, &mut pos, &mut partial, &mut lines, &mut buf);
                    f = Some(nf);
                }
            }
            _ => {}
        }
        if !lines.is_empty() && !ctx.emit(json!({"lines": lines})) {
            break;
        }
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// Journal

fn journal_args(unit: &Option<String>, n: usize, follow: bool, json_out: bool, since: Option<i64>) -> Vec<String> {
    let mut a = vec!["--no-pager".to_string(), "-q".to_string(), format!("-n{}", n)];
    a.push(if json_out { "-ojson".into() } else { "-oshort-iso".into() });
    if let Some(u) = unit {
        a.push(format!("--unit={}", u));
    }
    if let Some(s) = since {
        a.push(format!("--since=@{}", s));
    }
    if follow {
        a.push("-f".into());
    }
    a
}

fn check_journal_err(o: &util::CmdOutput) -> RpcResult<()> {
    if o.status != Some(0) && o.stdout.is_empty() {
        let msg = String::from_utf8_lossy(&o.stderr).trim().to_string();
        let code = if msg.contains("ermission") || msg.contains("not seeing messages") { "permission_denied" } else { "unavailable" };
        return Err(RpcError::new(code, if msg.is_empty() { "journalctl failed".into() } else { msg }));
    }
    Ok(())
}

fn journal_lines(unit: &Option<String>, n: usize) -> RpcResult<Vec<String>> {
    let args = journal_args(unit, n, false, false, None);
    let argv: Vec<&str> = args.iter().map(|s| s.as_str()).collect();
    let o = util::run_cmd("journalctl", &argv, Duration::from_secs(20), 64 * 1024 * 1024).map_err(|e| RpcError::new("unavailable", format!("journalctl: {}", e)))?;
    check_journal_err(&o)?;
    let mut lines = split_lines(&o.stdout);
    if lines.last().map_or(false, |l| l.is_empty()) {
        lines.pop();
    }
    Ok(lines)
}

/// Spawn a long-running command and forward its stdout lines over a channel.
fn spawn_lines(prog: &str, args: &[String]) -> RpcResult<(std::process::Child, Receiver<String>)> {
    let exe = util::which(prog).ok_or_else(|| RpcError::new("unavailable", format!("{} not found", prog)))?;
    use std::os::unix::process::CommandExt;
    let mut child = Command::new(exe)
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .env("SYSTEMD_PAGER", "")
        .process_group(0)
        .spawn()
        .map_err(|e| RpcError::new("unavailable", format!("{}: {}", prog, e)))?;
    let out = child.stdout.take().unwrap();
    let (tx, rx) = channel();
    std::thread::spawn(move || {
        let mut r = BufReader::new(out);
        let mut line = Vec::new();
        loop {
            line.clear();
            match r.read_until(b'\n', &mut line) {
                Ok(0) | Err(_) => break,
                Ok(_) => {
                    if tx.send(clip(String::from_utf8_lossy(&line).into_owned())).is_err() {
                        break;
                    }
                }
            }
        }
    });
    Ok((child, rx))
}

/// Forward lines from a channel to the stream in batches until cancel/EOF.
fn pump(ctx: &Ctx, rx: &Receiver<String>) {
    let mut batch: Vec<String> = Vec::new();
    let mut last = Instant::now();
    loop {
        if ctx.cancelled() {
            return;
        }
        match rx.recv_timeout(Duration::from_millis(100)) {
            Ok(l) => {
                batch.push(l);
                if batch.len() < 500 && last.elapsed() < Duration::from_millis(100) {
                    continue;
                }
            }
            Err(RecvTimeoutError::Timeout) => {}
            Err(RecvTimeoutError::Disconnected) => {
                if !batch.is_empty() {
                    ctx.emit(json!({"lines": batch}));
                }
                return;
            }
        }
        if !batch.is_empty() {
            if !ctx.emit(json!({"lines": std::mem::take(&mut batch)})) {
                return;
            }
        }
        last = Instant::now();
    }
}

// ---------------------------------------------------------------------------
// Docker

fn docker_logs_path(c: &str, n: usize, follow: bool, since: Option<i64>) -> String {
    let mut p = format!("/containers/{}/logs?stdout=1&stderr=1&timestamps=1&tail={}", docker::qenc(c), n);
    if follow {
        p.push_str("&follow=1");
    }
    if let Some(s) = since {
        p.push_str(&format!("&since={}", s));
    }
    p
}

fn docker_lines(c: &str, n: usize, since: Option<i64>) -> RpcResult<Vec<String>> {
    match docker::get(&docker_logs_path(c, n, false, since), Some(Duration::from_secs(20))) {
        Ok(resp) => {
            if resp.status == 404 {
                return Err(RpcError::new("not_found", format!("container {} not found", c)));
            }
            if resp.status >= 300 {
                let mut b = String::new();
                let _ = resp.body.take(4096).read_to_string(&mut b);
                return Err(RpcError::new("unavailable", format!("docker: {}", b.trim())));
            }
            let mut data = Vec::new();
            docker::LogDemux::new(resp.body).take(64 * 1024 * 1024).read_to_end(&mut data).map_err(|e| RpcError::new("io_error", e.to_string()))?;
            let mut lines = split_lines(&data);
            if lines.last().map_or(false, |l| l.is_empty()) {
                lines.pop();
            }
            Ok(lines)
        }
        Err(e) => {
            // Fallback to the CLI (e.g. rootless docker / podman shim).
            let ns = n.to_string();
            let mut args = vec!["logs", "-t", "--tail", &ns];
            let since_s;
            if let Some(s) = since {
                since_s = s.to_string();
                args.push("--since");
                args.push(&since_s);
            }
            args.push(c);
            let o = util::run_cmd("docker", &args, Duration::from_secs(20), 64 * 1024 * 1024).map_err(|_| {
                if e.kind() == std::io::ErrorKind::PermissionDenied {
                    RpcError::new("permission_denied", "cannot access the docker socket")
                } else {
                    RpcError::new("unavailable", format!("docker unavailable: {}", e))
                }
            })?;
            if o.status != Some(0) {
                return Err(RpcError::new("unavailable", String::from_utf8_lossy(&o.stderr).trim().to_string()));
            }
            // CLI interleaves stdout and stderr only partially; good enough.
            let mut lines = split_lines(&o.stdout);
            lines.extend(split_lines(&o.stderr));
            lines.retain(|l| !l.is_empty());
            Ok(lines)
        }
    }
}

fn follow_docker(ctx: &Ctx, c: &str, n: usize) -> RpcResult<()> {
    let resp = match docker::get(&docker_logs_path(c, n, true, None), None) {
        Ok(r) => r,
        Err(_) => {
            // CLI fallback.
            let args: Vec<String> = vec!["logs".into(), "-f".into(), "-t".into(), "--tail".into(), n.to_string(), c.to_string()];
            let (mut child, rx) = spawn_lines("docker", &args)?;
            ctx.start_stream();
            pump(ctx, &rx);
            util::kill_group(child.id() as i32);
            let _ = child.wait();
            return Ok(());
        }
    };
    if resp.status >= 300 {
        return Err(RpcError::new(if resp.status == 404 { "not_found" } else { "unavailable" }, format!("docker logs status {}", resp.status)));
    }
    ctx.start_stream();
    let sock = resp.sock;
    let (tx, rx) = channel();
    let body = resp.body;
    std::thread::spawn(move || {
        let mut r = BufReader::new(docker::LogDemux::new(body));
        let mut line = Vec::new();
        loop {
            line.clear();
            match r.read_until(b'\n', &mut line) {
                Ok(0) | Err(_) => break,
                Ok(_) => {
                    if tx.send(clip(String::from_utf8_lossy(&line).into_owned())).is_err() {
                        break;
                    }
                }
            }
        }
    });
    pump(ctx, &rx);
    if let Some(s) = sock {
        let _ = s.shutdown(std::net::Shutdown::Both);
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// RPC

pub fn read_lines(src: &Source, n: usize) -> RpcResult<Vec<String>> {
    match src {
        Source::File(p) => Ok(tail_file(p, n)?.0),
        Source::Journal(u) => journal_lines(u, n),
        Source::Docker(c) => docker_lines(c, n, None),
    }
}

pub fn rpc_tail(ctx: &Ctx, p: &Value) -> RpcResult<Reply> {
    let src = parse_source(p.get("source"))?;
    let n = p_u64(p, "lines").unwrap_or(200).clamp(0, 100_000) as usize;
    let follow = util::p_bool(p, "follow").unwrap_or(false);
    if !follow {
        let lines = read_lines(&src, n)?;
        return rpc::ok(json!({"lines": lines}));
    }
    match &src {
        Source::File(path) => {
            let (lines, end) = tail_file(path, n)?;
            ctx.start_stream();
            if !lines.is_empty() {
                ctx.emit(json!({"lines": lines}));
            }
            follow_file(ctx, path, end)?;
        }
        Source::Journal(u) => {
            let args = journal_args(u, n, true, false, None);
            let (mut child, rx) = spawn_lines("journalctl", &args)?;
            ctx.start_stream();
            pump(ctx, &rx);
            util::kill_group(child.id() as i32);
            let _ = child.wait();
        }
        Source::Docker(c) => follow_docker(ctx, c, n)?,
    }
    Ok(Reply::Streamed)
}

/// A log line prepared for mining.
pub struct Mined {
    pub ts: Option<i64>,
    pub msg: String,
    pub level: Level,
    pub raw: String,
}

pub fn prepare_line(raw: &str, strip_prefix: bool) -> Mined {
    let (ts, rest) = drain::extract_ts(raw);
    let msg = if strip_prefix && ts.is_some() { drain::strip_syslog_prefix(rest) } else { rest.to_string() };
    let level = drain::guess_level(&msg);
    Mined { ts, msg, level, raw: raw.to_string() }
}

/// journalctl -o json lines → Mined (uses PRIORITY for the level).
pub fn parse_journal_json(line: &str) -> Option<Mined> {
    let v: Value = serde_json::from_str(line).ok()?;
    let msg = match v.get("MESSAGE")? {
        Value::String(s) => s.clone(),
        Value::Array(bytes) => String::from_utf8_lossy(&bytes.iter().filter_map(|b| b.as_u64().map(|x| x as u8)).collect::<Vec<u8>>()).into_owned(),
        _ => return None,
    };
    let ts = v.get("__REALTIME_TIMESTAMP").and_then(|t| t.as_str()).and_then(|t| t.parse::<i64>().ok()).map(|us| us / 1_000_000);
    let ident = v.get("SYSLOG_IDENTIFIER").and_then(|t| t.as_str()).unwrap_or("");
    let prio = v.get("PRIORITY").and_then(|t| t.as_str()).and_then(|t| t.parse::<u32>().ok());
    let guessed = drain::guess_level(&msg);
    let level = match prio.map(Level::from_priority) {
        Some(l) if l < guessed || guessed == Level::Unknown => l,
        _ => guessed,
    };
    let full = if ident.is_empty() { msg.clone() } else { format!("{}: {}", ident, msg) };
    Some(Mined { ts, msg: full.clone(), level, raw: clip(full) })
}

pub fn rpc_patterns(ctx: &Ctx, p: &Value) -> RpcResult<Reply> {
    let src = parse_source(p.get("source"))?;
    let n = p_u64(p, "lines").unwrap_or(5000).clamp(1, 200_000) as usize;
    let since = p_u64(p, "since_minutes").filter(|m| *m > 0).map(|m| util::now_s() as i64 - (m as i64) * 60);
    let limit = p_u64(p, "limit").unwrap_or(100).clamp(1, 1000) as usize;
    let mut d = Drain::default();
    let mut feed = |m: Mined| {
        if let (Some(s), Some(t)) = (since, m.ts) {
            if t < s {
                return;
            }
        }
        if m.msg.trim().is_empty() {
            return;
        }
        d.add(&m.msg, m.ts, m.level, &m.raw);
    };
    match &src {
        Source::Journal(u) => {
            let args = journal_args(u, n, false, true, since);
            let argv: Vec<&str> = args.iter().map(|s| s.as_str()).collect();
            let o = util::run_cmd("journalctl", &argv, Duration::from_secs(30), 256 * 1024 * 1024).map_err(|e| RpcError::new("unavailable", format!("journalctl: {}", e)))?;
            check_journal_err(&o)?;
            for line in o.stdout.split(|&b| b == b'\n') {
                if ctx.cancelled() {
                    break;
                }
                if let Some(m) = std::str::from_utf8(line).ok().and_then(parse_journal_json) {
                    feed(m);
                }
            }
        }
        Source::Docker(c) => {
            for l in docker_lines(c, n, since)? {
                feed(prepare_line(&l, false));
            }
        }
        Source::File(path) => {
            let (lines, _) = tail_file(path, n)?;
            let mut last_ts = None;
            for l in lines {
                let mut m = prepare_line(&l, true);
                // Continuation lines (stack traces) inherit the previous timestamp.
                if m.ts.is_none() {
                    m.ts = last_ts;
                } else {
                    last_ts = m.ts;
                }
                feed(m);
            }
        }
    }
    let total = d.total;
    rpc::ok(json!({"templates": d.results(limit), "total_lines": total, "clusters": d.clusters.len()}))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tail_reads_last_lines() {
        let p = std::env::temp_dir().join(format!("slashd-tail-{}-{}.log", std::process::id(), util::now_ms()));
        let mut s = String::new();
        for i in 0..100_000 {
            s.push_str(&format!("line {}\n", i));
        }
        std::fs::write(&p, &s).unwrap();
        let (l, end) = tail_file(&p, 3).unwrap();
        assert_eq!(l, vec!["line 99997", "line 99998", "line 99999"]);
        assert_eq!(end, s.len() as u64);
        std::fs::write(&p, "a\nb").unwrap();
        assert_eq!(tail_file(&p, 5).unwrap().0, vec!["a", "b"]);
        std::fs::write(&p, "").unwrap();
        assert!(tail_file(&p, 5).unwrap().0.is_empty());
        let _ = std::fs::remove_file(&p);
    }

    #[test]
    fn journal_json() {
        let l = r#"{"__REALTIME_TIMESTAMP":"1709209815000000","MESSAGE":"Out of memory: Killed process 123 (java)","PRIORITY":"3","SYSLOG_IDENTIFIER":"kernel"}"#;
        let m = parse_journal_json(l).unwrap();
        assert_eq!(m.ts, Some(1709209815));
        assert_eq!(m.level, Level::Error);
        assert!(m.msg.starts_with("kernel: Out of memory"));
        let l = r#"{"MESSAGE":[104,105],"PRIORITY":"6"}"#;
        assert_eq!(parse_journal_json(l).unwrap().msg, "hi");
    }

    #[test]
    fn sources() {
        assert!(matches!(parse_source(Some(&json!({"kind":"journal","unit":"nginx.service"}))).unwrap(), Source::Journal(Some(_))));
        assert!(parse_source(Some(&json!({"kind":"journal","unit":"--all"}))).is_err());
        assert!(parse_source(Some(&json!({"kind":"docker","container":"../x"}))).is_err());
        assert!(parse_source(Some(&json!({"kind":"nope"}))).is_err());
    }
}
