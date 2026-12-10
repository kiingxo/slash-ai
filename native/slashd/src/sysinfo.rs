//! Host identification for `hello`.

use crate::rpc::{self, Ctx, Reply};
use crate::util::{self, RpcResult};
use serde_json::{json, Value};
use std::path::Path;

pub fn parse_os_release(s: &str) -> Option<String> {
    let mut name = None;
    let mut pretty = None;
    for line in s.lines() {
        let line = line.trim();
        if let Some((k, v)) = line.split_once('=') {
            let v = v.trim().trim_matches('"').trim_matches('\'').to_string();
            match k {
                "PRETTY_NAME" => pretty = Some(v),
                "NAME" => name = Some(v),
                _ => {}
            }
        }
    }
    pretty.or(name).filter(|s| !s.is_empty())
}

pub fn os_pretty_name() -> String {
    for p in ["/etc/os-release", "/usr/lib/os-release"] {
        if let Some(n) = util::read_file_string(p).and_then(|s| parse_os_release(&s)) {
            return n;
        }
    }
    if let Some(s) = util::read_file_string("/etc/alpine-release") {
        return format!("Alpine Linux {}", s.trim());
    }
    if let Some(s) = util::read_file_string("/etc/redhat-release") {
        return s.trim().to_string();
    }
    uname().0
}

/// (sysname, release, machine, nodename)
pub fn uname() -> (String, String, String, String) {
    unsafe {
        let mut u: libc::utsname = std::mem::zeroed();
        if libc::uname(&mut u) != 0 {
            return (std::env::consts::OS.into(), String::new(), std::env::consts::ARCH.into(), String::new());
        }
        let f = |p: &[libc::c_char]| std::ffi::CStr::from_ptr(p.as_ptr()).to_string_lossy().into_owned();
        (f(&u.sysname), f(&u.release), f(&u.machine), f(&u.nodename))
    }
}

pub fn hostname() -> String {
    if let Some(h) = util::read_file_string("/proc/sys/kernel/hostname") {
        let h = h.trim();
        if !h.is_empty() {
            return h.to_string();
        }
    }
    uname().3
}

pub fn uptime_s() -> u64 {
    util::read_file_string("/proc/uptime")
        .and_then(|s| s.split_whitespace().next().and_then(|v| v.parse::<f64>().ok()))
        .map(|f| f as u64)
        .unwrap_or_else(|| {
            // Non-Linux fallback: boot time via sysctl is not worth it; report 0.
            0
        })
}

pub fn cores() -> usize {
    if let Some(s) = util::read_file_string("/proc/stat") {
        let n = s.lines().filter(|l| l.starts_with("cpu") && l.as_bytes().get(3).map_or(false, |c| c.is_ascii_digit())).count();
        if n > 0 {
            return n;
        }
    }
    std::thread::available_parallelism().map(|n| n.get()).unwrap_or(1)
}

pub fn has_systemd() -> bool {
    Path::new("/run/systemd/system").is_dir()
}

pub fn rpc_hello(_ctx: &Ctx, _p: &Value) -> RpcResult<Reply> {
    let (sys, rel, machine, _) = uname();
    let kernel = util::read_file_string("/proc/sys/kernel/osrelease").map(|s| s.trim().to_string()).unwrap_or(rel);
    let docker = crate::docker::available();
    rpc::ok(json!({
        "version": util::VERSION,
        "hostname": hostname(),
        "os": os_pretty_name(),
        "kernel": kernel,
        "kernel_name": sys,
        "arch": machine,
        "uptime_s": uptime_s(),
        "cores": cores(),
        "user": util::current_user(),
        "uid": util::euid(),
        "home": util::home_dir().to_string_lossy(),
        "is_root": util::euid() == 0,
        "has_systemd": has_systemd(),
        "has_docker": docker,
        "in_container": in_container(),
        "pid": std::process::id(),
        "slash_dir": util::slash_dir().to_string_lossy(),
        "daemon_running": crate::daemon::running_pid().is_some(),
        "capabilities": rpc::capabilities(),
    }))
}

pub fn in_container() -> bool {
    if Path::new("/.dockerenv").exists() || Path::new("/run/.containerenv").exists() {
        return true;
    }
    util::read_file_string("/proc/1/cgroup")
        .map(|s| s.contains("/docker/") || s.contains("/kubepods") || s.contains("/lxc/") || s.contains("containerd"))
        .unwrap_or(false)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn os_release() {
        let s = "NAME=\"Ubuntu\"\nVERSION=\"22.04.3 LTS (Jammy Jellyfish)\"\nPRETTY_NAME=\"Ubuntu 22.04.3 LTS\"\nID=ubuntu\n";
        assert_eq!(parse_os_release(s).unwrap(), "Ubuntu 22.04.3 LTS");
        assert_eq!(parse_os_release("NAME=Alpine\n").unwrap(), "Alpine");
        assert!(parse_os_release("").is_none());
    }
}
