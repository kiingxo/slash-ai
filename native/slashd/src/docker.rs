//! Minimal Docker Engine API client over the unix socket (HTTP/1.1, no deps).

use serde_json::Value;
use std::io::{self, BufRead, BufReader, Read, Write};
use std::os::unix::net::UnixStream;
use std::path::PathBuf;
use std::time::Duration;

pub fn socket_path() -> PathBuf {
    if let Ok(h) = std::env::var("DOCKER_HOST") {
        if let Some(p) = h.strip_prefix("unix://") {
            return PathBuf::from(p);
        }
    }
    PathBuf::from("/var/run/docker.sock")
}

/// True if the Engine API socket accepts connections from this user.
pub fn available() -> bool {
    UnixStream::connect(socket_path()).is_ok()
}

pub struct Response {
    pub status: u16,
    pub body: Box<dyn Read + Send>,
    /// A handle to the socket, so a blocked streaming read can be interrupted.
    pub sock: Option<UnixStream>,
}

/// Issue a GET; returns the status and a body reader (de-chunked when needed).
pub fn get(path: &str, timeout: Option<Duration>) -> io::Result<Response> {
    let mut s = UnixStream::connect(socket_path())?;
    let sock = s.try_clone().ok();
    s.set_read_timeout(timeout)?;
    s.set_write_timeout(Some(Duration::from_secs(5)))?;
    write!(s, "GET {} HTTP/1.1\r\nHost: docker\r\nUser-Agent: slashd\r\nConnection: close\r\n\r\n", path)?;
    s.flush()?;
    let mut r = BufReader::with_capacity(32 * 1024, s);
    let mut line = String::new();
    r.read_line(&mut line)?;
    let status: u16 = line.split_whitespace().nth(1).and_then(|c| c.parse().ok()).ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, "bad http status line"))?;
    let mut chunked = false;
    let mut length: Option<u64> = None;
    loop {
        line.clear();
        if r.read_line(&mut line)? == 0 {
            break;
        }
        let l = line.trim_end();
        if l.is_empty() {
            break;
        }
        if let Some((k, v)) = l.split_once(':') {
            let k = k.trim().to_ascii_lowercase();
            let v = v.trim();
            if k == "transfer-encoding" && v.to_ascii_lowercase().contains("chunked") {
                chunked = true;
            } else if k == "content-length" {
                length = v.parse().ok();
            }
        }
    }
    let body: Box<dyn Read + Send> = if chunked {
        Box::new(Chunked { inner: r, left: 0, done: false })
    } else if let Some(n) = length {
        Box::new(r.take(n))
    } else {
        Box::new(r)
    };
    Ok(Response { status, body, sock })
}

/// GET and parse a JSON body (body capped at 32 MiB).
pub fn get_json(path: &str, timeout: Duration) -> io::Result<Value> {
    let resp = get(path, Some(timeout))?;
    let mut body = Vec::new();
    resp.body.take(32 * 1024 * 1024).read_to_end(&mut body)?;
    if resp.status >= 300 {
        let msg = serde_json::from_slice::<Value>(&body)
            .ok()
            .and_then(|v| v.get("message").and_then(|m| m.as_str()).map(String::from))
            .unwrap_or_else(|| format!("docker api status {}", resp.status));
        let kind = if resp.status == 404 { io::ErrorKind::NotFound } else { io::ErrorKind::Other };
        return Err(io::Error::new(kind, msg));
    }
    serde_json::from_slice(&body).map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))
}

pub struct Chunked<R: BufRead> {
    inner: R,
    left: u64,
    done: bool,
}

impl<R: BufRead> Read for Chunked<R> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        if self.done || buf.is_empty() {
            return Ok(0);
        }
        if self.left == 0 {
            let mut line = String::new();
            // Skip the CRLF that terminates the previous chunk (if any).
            loop {
                line.clear();
                if self.inner.read_line(&mut line)? == 0 {
                    self.done = true;
                    return Ok(0);
                }
                if !line.trim().is_empty() {
                    break;
                }
            }
            let size_str = line.trim().split(';').next().unwrap_or("0");
            let size = u64::from_str_radix(size_str, 16).map_err(|_| io::Error::new(io::ErrorKind::InvalidData, "bad chunk size"))?;
            if size == 0 {
                self.done = true;
                return Ok(0);
            }
            self.left = size;
        }
        let want = (buf.len() as u64).min(self.left) as usize;
        let n = self.inner.read(&mut buf[..want])?;
        if n == 0 {
            self.done = true;
            return Ok(0);
        }
        self.left -= n as u64;
        Ok(n)
    }
}

/// Demultiplex docker's log stream framing ([stream,0,0,0,len_be32] + payload).
/// Containers with a TTY have no framing; detect on the first 8 bytes.
pub struct LogDemux<R: Read> {
    inner: R,
    framed: Option<bool>,
    pending: Vec<u8>,
    left: usize,
}

impl<R: Read> LogDemux<R> {
    pub fn new(inner: R) -> Self {
        LogDemux { inner, framed: None, pending: Vec::new(), left: 0 }
    }
    fn read_exact_or_eof(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let mut got = 0;
        while got < buf.len() {
            let n = self.inner.read(&mut buf[got..])?;
            if n == 0 {
                break;
            }
            got += n;
        }
        Ok(got)
    }
}

impl<R: Read> Read for LogDemux<R> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        if !self.pending.is_empty() {
            let n = buf.len().min(self.pending.len());
            buf[..n].copy_from_slice(&self.pending[..n]);
            self.pending.drain(..n);
            return Ok(n);
        }
        if self.framed == Some(false) {
            return self.inner.read(buf);
        }
        if self.left == 0 {
            let mut hdr = [0u8; 8];
            let got = self.read_exact_or_eof(&mut hdr)?;
            if got == 0 {
                return Ok(0);
            }
            let looks_framed = got == 8 && hdr[0] <= 2 && hdr[1] == 0 && hdr[2] == 0 && hdr[3] == 0;
            if self.framed.is_none() {
                self.framed = Some(looks_framed);
            }
            if !looks_framed {
                self.framed = Some(false);
                self.pending.extend_from_slice(&hdr[..got]);
                return self.read(buf);
            }
            self.left = u32::from_be_bytes([hdr[4], hdr[5], hdr[6], hdr[7]]) as usize;
            if self.left == 0 {
                return self.read(buf);
            }
        }
        let want = buf.len().min(self.left);
        let n = self.inner.read(&mut buf[..want])?;
        self.left -= n;
        Ok(n)
    }
}

/// Resolve a container name or id prefix to its canonical id (validated charset).
pub fn safe_ref(r: &str) -> Option<String> {
    let r = r.trim().trim_start_matches('/');
    if r.is_empty() || r.len() > 128 || !r.chars().all(|c| c.is_ascii_alphanumeric() || "_.-".contains(c)) {
        return None;
    }
    Some(r.to_string())
}

/// Percent-encode a query value.
pub fn qenc(s: &str) -> String {
    let mut o = String::new();
    for b in s.bytes() {
        if b.is_ascii_alphanumeric() || b"-_.~".contains(&b) {
            o.push(b as char);
        } else {
            o.push_str(&format!("%{:02X}", b));
        }
    }
    o
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn chunked_decode() {
        let raw = b"5\r\nhello\r\n7\r\n, world\r\n0\r\n\r\n";
        let mut c = Chunked { inner: &raw[..], left: 0, done: false };
        let mut s = String::new();
        c.read_to_string(&mut s).unwrap();
        assert_eq!(s, "hello, world");
    }

    #[test]
    fn demux_framed_and_raw() {
        let mut framed = vec![1u8, 0, 0, 0, 0, 0, 0, 6];
        framed.extend_from_slice(b"line1\n");
        framed.extend_from_slice(&[2, 0, 0, 0, 0, 0, 0, 4]);
        framed.extend_from_slice(b"err\n");
        let mut s = String::new();
        LogDemux::new(&framed[..]).read_to_string(&mut s).unwrap();
        assert_eq!(s, "line1\nerr\n");

        let raw = b"plain tty output\nmore\n";
        let mut s = String::new();
        LogDemux::new(&raw[..]).read_to_string(&mut s).unwrap();
        assert_eq!(s, "plain tty output\nmore\n");
    }

    #[test]
    fn refs() {
        assert_eq!(safe_ref("/web-1").unwrap(), "web-1");
        assert!(safe_ref("../../x").is_none());
        assert!(safe_ref("a?b").is_none());
    }
}
