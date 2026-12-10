//! Outbound HTTPS without a TLS crate: shell out to `curl` (or GNU `wget`).
//!
//! Secrets never reach argv. The URL, headers and options go into a 0600
//! config file (`curl -K file`, `wget --config file -i urlfile`) that is
//! deleted afterwards; request bodies go over stdin (curl) or a 0600 file.

use crate::util::{self, RpcError, RpcResult, TempFile};
use sha2::{Digest, Sha256};
use std::io::Write;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

pub struct Request<'a> {
    pub method: &'a str,
    pub url: &'a str,
    pub headers: Vec<(String, String)>,
    pub body: Option<Vec<u8>>,
    pub timeout: Duration,
    pub follow: bool,
    /// Response bodies are cut to this many bytes.
    pub max_body: usize,
}

impl<'a> Request<'a> {
    pub fn get(url: &'a str, timeout: Duration) -> Self {
        Request { method: "GET", url, headers: Vec::new(), body: None, timeout, follow: true, max_body: 1 << 20 }
    }
    pub fn post(url: &'a str, headers: Vec<(String, String)>, body: Vec<u8>, timeout: Duration) -> Self {
        Request { method: "POST", url, headers, body: Some(body), timeout, follow: false, max_body: 4 << 20 }
    }
}

#[derive(Debug)]
pub struct Response {
    pub status: u16,
    pub body: Vec<u8>,
    pub elapsed_ms: u64,
}

impl Response {
    pub fn ok(&self) -> bool {
        (200..300).contains(&self.status)
    }
    pub fn text(&self) -> String {
        String::from_utf8_lossy(&self.body).into_owned()
    }
}

const MARK: &str = "~~SLASHD-HTTP~~";

/// Which client is available ("curl", "wget" or None).
pub fn client() -> Option<&'static str> {
    if util::which("curl").is_some() {
        Some("curl")
    } else if util::which("wget").is_some() {
        Some("wget")
    } else {
        None
    }
}

fn check_url(url: &str) -> RpcResult<()> {
    let l = url.to_ascii_lowercase();
    if !(l.starts_with("https://") || l.starts_with("http://")) {
        return Err(RpcError::invalid("url must start with http:// or https://"));
    }
    if url.chars().any(|c| c.is_control() || c == ' ') {
        return Err(RpcError::invalid("url contains spaces or control characters"));
    }
    Ok(())
}

/// Quote a value for a curl config file (`"…"` with backslash escapes, no newlines).
pub fn curl_quote(s: &str) -> String {
    let mut o = String::with_capacity(s.len() + 2);
    o.push('"');
    for c in s.chars() {
        match c {
            '\\' => o.push_str("\\\\"),
            '"' => o.push_str("\\\""),
            '\r' | '\n' | '\0' => {}
            '\t' => o.push_str("\\t"),
            c => o.push(c),
        }
    }
    o.push('"');
    o
}

fn header_safe(s: &str) -> String {
    s.chars().filter(|c| !c.is_control()).collect::<String>().trim().to_string()
}

pub fn curl_config(r: &Request) -> String {
    let secs = r.timeout.as_secs().max(1);
    let mut c = String::new();
    c.push_str(&format!("url = {}\n", curl_quote(r.url)));
    c.push_str(&format!("request = {}\n", curl_quote(r.method)));
    for (k, v) in &r.headers {
        let k = header_safe(k);
        if k.is_empty() || k.contains(':') {
            continue;
        }
        c.push_str(&format!("header = {}\n", curl_quote(&format!("{}: {}", k, header_safe(v)))));
    }
    c.push_str(&format!("user-agent = {}\n", curl_quote(&format!("slashd/{}", util::VERSION))));
    c.push_str(&format!("max-time = {}\nconnect-timeout = {}\n", secs, secs.min(10)));
    c.push_str("silent\nshow-error\nproto = \"=http,https\"\nproto-redir = \"=http,https\"\n");
    if r.follow {
        c.push_str("location\nmax-redirs = 5\n");
    }
    if r.body.is_some() {
        c.push_str("data-binary = \"@-\"\n");
    }
    c.push_str(&format!("write-out = {}\n", curl_quote(&format!("{}%{{http_code}}", MARK))));
    c
}

/// Split curl's stdout into (body, status).
pub fn split_curl_output(out: &[u8]) -> (Vec<u8>, u16) {
    let m = MARK.as_bytes();
    match out.windows(m.len()).rposition(|w| w == m) {
        Some(i) => {
            let status = std::str::from_utf8(&out[i + m.len()..]).ok().and_then(|s| s.trim().parse().ok()).unwrap_or(0);
            (out[..i].to_vec(), status)
        }
        None => (out.to_vec(), 0),
    }
}

/// Run a helper with stdin bytes, a hard deadline and an output cap.
fn run(exe: &std::path::Path, args: &[&str], input: Option<Vec<u8>>, deadline: Duration, cap: usize) -> std::io::Result<util::CmdOutput> {
    use std::os::unix::process::CommandExt;
    let mut cmd = Command::new(exe);
    cmd.args(args)
        .stdin(if input.is_some() { Stdio::piped() } else { Stdio::null() })
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .env("LC_ALL", "C")
        .process_group(0);
    // Don't let a user .curlrc / .wgetrc change behaviour.
    cmd.env_remove("CURL_HOME").env("WGETRC", "/dev/null");
    let mut child = cmd.spawn()?;
    if let (Some(mut w), Some(data)) = (child.stdin.take(), input) {
        std::thread::spawn(move || {
            let _ = w.write_all(&data);
        });
    }
    let (Some(mut out), Some(mut err)) = (child.stdout.take(), child.stderr.take()) else {
        util::kill_group(child.id() as i32);
        let _ = child.wait();
        return Err(std::io::Error::new(std::io::ErrorKind::Other, "no pipes"));
    };
    let t_out = std::thread::spawn(move || util::read_capped(&mut out, cap));
    let t_err = std::thread::spawn(move || util::read_capped(&mut err, 64 * 1024));
    let start = Instant::now();
    let mut timed_out = false;
    let status = loop {
        match child.try_wait()? {
            Some(s) => break s.code(),
            None if start.elapsed() > deadline => {
                timed_out = true;
                util::kill_group(child.id() as i32);
                let _ = child.wait();
                break None;
            }
            None => std::thread::sleep(Duration::from_millis(20)),
        }
    };
    Ok(util::CmdOutput { status, stdout: t_out.join().unwrap_or_default(), stderr: t_err.join().unwrap_or_default(), timed_out })
}

pub fn request(r: &Request) -> RpcResult<Response> {
    check_url(r.url)?;
    let deadline = r.timeout + Duration::from_secs(5);
    let t0 = Instant::now();
    if let Some(curl) = util::which("curl") {
        let cfg = TempFile::create("curl", curl_config(r).as_bytes()).map_err(|e| RpcError::new("io_error", format!("temp file: {}", e)))?;
        let path = cfg.path.to_string_lossy().into_owned();
        // -q must come first: ignore ~/.curlrc.
        let o = run(&curl, &["-q", "-K", &path], r.body.clone(), deadline, r.max_body + 4096).map_err(|e| RpcError::new("spawn_failed", format!("curl: {}", e)))?;
        drop(cfg);
        let elapsed_ms = t0.elapsed().as_millis() as u64;
        let (mut body, status) = split_curl_output(&o.stdout);
        body.truncate(r.max_body);
        if status == 0 || o.timed_out {
            let err = String::from_utf8_lossy(&o.stderr).trim().to_string();
            let code = if o.timed_out || o.status == Some(28) { "timeout" } else { "network_error" };
            return Err(RpcError::new(code, if err.is_empty() { format!("curl failed (exit {:?})", o.status) } else { util::trunc_chars(&err, 300) }));
        }
        return Ok(Response { status, body, elapsed_ms });
    }
    if let Some(wget) = util::which("wget") {
        let secs = r.timeout.as_secs().max(1);
        let mut rc = format!("timeout = {}\ntries = 1\nmax_redirect = {}\nuser_agent = slashd/{}\n", secs, if r.follow { 5 } else { 0 }, util::VERSION);
        for (k, v) in &r.headers {
            let k = header_safe(k);
            if !k.is_empty() && !k.contains(':') {
                rc.push_str(&format!("header = {}: {}\n", k, header_safe(v)));
            }
        }
        let body_file = match &r.body {
            Some(b) => Some(TempFile::create("wget-body", b).map_err(|e| RpcError::new("io_error", e.to_string()))?),
            None => None,
        };
        if let Some(bf) = &body_file {
            rc.push_str(&format!("post_file = {}\n", bf.path.display()));
        }
        if r.method != "GET" && r.method != "POST" {
            rc.push_str(&format!("method = {}\n", r.method));
        }
        let cfg = TempFile::create("wgetrc", rc.as_bytes()).map_err(|e| RpcError::new("io_error", e.to_string()))?;
        let urlf = TempFile::create("wget-url", format!("{}\n", r.url).as_bytes()).map_err(|e| RpcError::new("io_error", e.to_string()))?;
        let (c, u) = (cfg.path.to_string_lossy().into_owned(), urlf.path.to_string_lossy().into_owned());
        let o = run(&wget, &["--config", &c, "-q", "-S", "-O", "-", "--content-on-error", "-i", &u], None, deadline, r.max_body + 4096)
            .map_err(|e| RpcError::new("spawn_failed", format!("wget: {}", e)))?;
        let elapsed_ms = t0.elapsed().as_millis() as u64;
        let err = String::from_utf8_lossy(&o.stderr);
        let status = err.lines().filter_map(|l| l.trim().strip_prefix("HTTP/")).filter_map(|l| l.split_whitespace().nth(1)).filter_map(|c| c.parse::<u16>().ok()).last().unwrap_or(0);
        if status == 0 {
            if err.contains("unrecognized option") || err.contains("BusyBox") {
                return Err(RpcError::new("unavailable", "curl is required (this wget does not support --config)"));
            }
            let code = if o.timed_out { "timeout" } else { "network_error" };
            return Err(RpcError::new(code, util::trunc_chars(err.trim(), 300)));
        }
        let mut body = o.stdout;
        body.truncate(r.max_body);
        return Ok(Response { status, body, elapsed_ms });
    }
    Err(RpcError::new("unavailable", "neither curl nor wget is installed; install curl to enable outbound HTTP"))
}

// ---------------------------------------------------------------------------
// HMAC-SHA256 (RFC 2104)

pub fn hmac_sha256(key: &[u8], msg: &[u8]) -> [u8; 32] {
    let mut k = [0u8; 64];
    if key.len() > 64 {
        k[..32].copy_from_slice(&Sha256::digest(key));
    } else {
        k[..key.len()].copy_from_slice(key);
    }
    let mut ipad = [0x36u8; 64];
    let mut opad = [0x5cu8; 64];
    for i in 0..64 {
        ipad[i] ^= k[i];
        opad[i] ^= k[i];
    }
    let mut h = Sha256::new();
    h.update(ipad);
    h.update(msg);
    let inner = h.finalize();
    let mut h = Sha256::new();
    h.update(opad);
    h.update(inner);
    h.finalize().into()
}

/// `sha256=<hex>` as sent in `X-Slash-Signature` (same as the Dart `signBody`).
pub fn sign_body(secret: &str, body: &str) -> String {
    format!("sha256={}", util::hex(&hmac_sha256(secret.as_bytes(), body.as_bytes())))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hmac_rfc4231() {
        // Test case 2 (also asserted by the Dart tests).
        assert_eq!(sign_body("Jefe", "what do ya want for nothing?"), "sha256=5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843");
        // Test case 6: key longer than the block size.
        let key = [0xaau8; 131];
        assert_eq!(
            util::hex(&hmac_sha256(&key, b"Test Using Larger Than Block-Size Key - Hash Key First")),
            "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54"
        );
    }

    #[test]
    fn curl_config_has_no_injection() {
        let r = Request::post("https://x.test/a\"b", vec![("X-A".into(), "v\nurl = \"http://evil\"".into()), ("Bad:Name".into(), "x".into())], b"{}".to_vec(), Duration::from_secs(15));
        let c = curl_config(&r);
        assert!(c.contains("url = \"https://x.test/a\\\"b\"\n"));
        assert!(c.contains("header = \"X-A: vurl = \\\"http://evil\\\"\"\n"));
        assert!(!c.contains("Bad:Name"));
        assert!(c.contains("data-binary = \"@-\""));
        assert_eq!(c.lines().filter(|l| l.starts_with("url")).count(), 1);
        assert!(check_url("file:///etc/passwd").is_err());
        assert!(check_url("https://a b").is_err());
    }

    #[test]
    fn curl_output_split() {
        let (b, s) = split_curl_output(b"{\"ok\":true}~~SLASHD-HTTP~~201");
        assert_eq!(b, b"{\"ok\":true}");
        assert_eq!(s, 201);
        assert_eq!(split_curl_output(b"garbage").1, 0);
        // curl reads `-w @file` from a file: the marker must not start with '@'.
        assert!(!MARK.starts_with('@'));
    }
}
