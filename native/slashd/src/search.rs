//! Parallel recursive regex search (ripgrep-lite).

use crate::rpc::{self, Ctx, Reply};
use crate::util::{self, p_bool, p_req_str, p_str, p_u64, RpcError, RpcResult};
use regex::bytes::{Regex, RegexBuilder};
use serde_json::{json, Value};
use std::collections::HashSet;
use std::fs;
use std::io::Read;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Condvar, Mutex};
use std::time::Instant;

// ---------------------------------------------------------------------------
// Globs

/// Translate a glob into an (unanchored) regex body.
/// `*` = any run without `/`, `**` = anything, `?` = one char, `[..]` classes, `{a,b}` alternation.
pub fn glob_to_regex(g: &str) -> String {
    let mut out = String::new();
    let chars: Vec<char> = g.chars().collect();
    let mut i = 0;
    let mut brace = 0;
    while i < chars.len() {
        let c = chars[i];
        match c {
            '*' => {
                if chars.get(i + 1) == Some(&'*') {
                    // "**/" matches zero or more directories
                    if chars.get(i + 2) == Some(&'/') {
                        out.push_str("(?:.*/)?");
                        i += 3;
                        continue;
                    }
                    out.push_str(".*");
                    i += 2;
                    continue;
                }
                out.push_str("[^/]*");
            }
            '?' => out.push_str("[^/]"),
            '[' => {
                let mut j = i + 1;
                let mut class = String::from("[");
                if chars.get(j) == Some(&'!') || chars.get(j) == Some(&'^') {
                    class.push('^');
                    j += 1;
                }
                let start = j;
                while j < chars.len() && (chars[j] != ']' || j == start) {
                    if chars[j] == '\\' {
                        class.push_str("\\\\");
                    } else {
                        class.push(chars[j]);
                    }
                    j += 1;
                }
                if j < chars.len() {
                    class.push(']');
                    out.push_str(&class);
                    i = j + 1;
                    continue;
                }
                out.push_str("\\[");
            }
            '{' => {
                brace += 1;
                out.push_str("(?:");
            }
            '}' if brace > 0 => {
                brace -= 1;
                out.push(')');
            }
            ',' if brace > 0 => out.push('|'),
            '\\' => {
                if let Some(n) = chars.get(i + 1) {
                    out.push_str(&regex::escape(&n.to_string()));
                    i += 2;
                    continue;
                }
            }
            c => out.push_str(&regex::escape(&c.to_string())),
        }
        i += 1;
    }
    for _ in 0..brace {
        out.push(')');
    }
    out
}

pub struct Glob {
    re: regex::Regex,
    /// Pattern contains '/': match against the relative path; else the basename.
    full_path: bool,
}

impl Glob {
    pub fn new(g: &str) -> Option<Glob> {
        let g = g.trim();
        let full_path = g.contains('/');
        let g = g.trim_start_matches("./").trim_start_matches('/');
        regex::Regex::new(&format!("^{}$", glob_to_regex(g))).ok().map(|re| Glob { re, full_path })
    }
    pub fn matches(&self, rel: &str, name: &str) -> bool {
        if self.full_path {
            self.re.is_match(rel)
        } else {
            self.re.is_match(name)
        }
    }
}

// ---------------------------------------------------------------------------
// .gitignore (root file only; simplified semantics)

struct IgnoreRule {
    re: regex::Regex,
    negate: bool,
    dir_only: bool,
}

pub struct Ignore {
    rules: Vec<IgnoreRule>,
}

impl Ignore {
    pub fn parse(s: &str) -> Ignore {
        let mut rules = Vec::new();
        for line in s.lines() {
            let mut l = line.trim_end();
            if l.is_empty() || l.starts_with('#') {
                continue;
            }
            let negate = l.starts_with('!');
            if negate {
                l = &l[1..];
            }
            let dir_only = l.ends_with('/');
            let l = l.trim_end_matches('/');
            if l.is_empty() {
                continue;
            }
            let anchored = l.starts_with('/') || l.trim_start_matches('/').contains('/');
            let body = glob_to_regex(l.trim_start_matches('/'));
            let pat = if anchored { format!("^{}(?:/.*)?$", body) } else { format!("(?:^|/){}(?:/.*)?$", body) };
            if let Ok(re) = regex::Regex::new(&pat) {
                rules.push(IgnoreRule { re, negate, dir_only });
            }
        }
        Ignore { rules }
    }

    /// `rel` is relative to the root, using '/' separators.
    pub fn is_ignored(&self, rel: &str, is_dir: bool) -> bool {
        let mut ignored = false;
        for r in &self.rules {
            if r.dir_only && !is_dir {
                // A dir-only rule can still match a parent directory of a file,
                // but we evaluate directories as we descend, so skip here.
                continue;
            }
            if r.re.is_match(rel) {
                ignored = !r.negate;
            }
        }
        ignored
    }
}

// ---------------------------------------------------------------------------
// Search

pub struct Opts {
    pub re: Regex,
    pub glob: Option<Glob>,
    pub ignore: Ignore,
    pub hidden: bool,
    pub follow: bool,
    pub max_results: usize,
    pub max_filesize: u64,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Match {
    pub path: String,
    pub line: usize,
    pub col: usize,
    pub text: String,
}

struct Shared<'a> {
    opts: &'a Opts,
    root: &'a Path,
    queue: Mutex<(Vec<PathBuf>, usize)>, // (pending dirs, active workers)
    cv: Condvar,
    results: Mutex<Vec<Match>>,
    count: AtomicUsize,
    files: AtomicUsize,
    stop: AtomicBool,
    truncated: AtomicBool,
    cancel: &'a AtomicBool,
    visited: Mutex<HashSet<(u64, u64)>>,
}

const SKIP_DIRS: &[&str] = &[".git", "node_modules", ".hg", ".svn"];
const SKIP_ABS: &[&str] = &["/proc", "/sys", "/dev", "/run"];

pub fn search(root: &Path, opts: &Opts, cancel: &AtomicBool) -> (Vec<Match>, usize, bool) {
    let threads = std::thread::available_parallelism().map(|n| n.get()).unwrap_or(2).clamp(1, 8);
    let shared = Shared {
        opts,
        root,
        queue: Mutex::new((Vec::new(), 0)),
        cv: Condvar::new(),
        results: Mutex::new(Vec::new()),
        count: AtomicUsize::new(0),
        files: AtomicUsize::new(0),
        stop: AtomicBool::new(false),
        truncated: AtomicBool::new(false),
        cancel,
        visited: Mutex::new(HashSet::new()),
    };
    let md = fs::metadata(root);
    match md {
        Ok(m) if m.is_file() => {
            let mut buf = Vec::new();
            let name = root.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
            search_file(&shared, root, &name, m.len(), &mut buf);
        }
        Ok(_) => {
            shared.queue.lock().unwrap().0.push(root.to_path_buf());
            std::thread::scope(|s| {
                for _ in 0..threads {
                    s.spawn(|| worker(&shared));
                }
            });
        }
        Err(_) => {}
    }
    let mut res = shared.results.into_inner().unwrap();
    res.sort_by(|a, b| a.path.cmp(&b.path).then(a.line.cmp(&b.line)));
    res.truncate(opts.max_results);
    (res, shared.files.load(Ordering::Relaxed), shared.truncated.load(Ordering::Relaxed))
}

fn worker(sh: &Shared) {
    let mut buf: Vec<u8> = Vec::with_capacity(64 * 1024);
    loop {
        let dir = {
            let mut q = sh.queue.lock().unwrap();
            loop {
                if sh.stop.load(Ordering::Relaxed) || sh.cancel.load(Ordering::Relaxed) {
                    sh.stop.store(true, Ordering::Relaxed);
                    sh.cv.notify_all();
                    return;
                }
                if let Some(d) = q.0.pop() {
                    q.1 += 1;
                    break d;
                }
                if q.1 == 0 {
                    sh.cv.notify_all();
                    return;
                }
                q = sh.cv.wait(q).unwrap();
            }
        };
        process_dir(sh, &dir, &mut buf);
        let mut q = sh.queue.lock().unwrap();
        q.1 -= 1;
        sh.cv.notify_all();
    }
}

fn rel_of<'a>(root: &Path, p: &'a Path) -> String {
    p.strip_prefix(root).map(|r| r.to_string_lossy().into_owned()).unwrap_or_else(|_| p.to_string_lossy().into_owned())
}

fn process_dir(sh: &Shared, dir: &Path, buf: &mut Vec<u8>) {
    let Ok(rd) = fs::read_dir(dir) else { return };
    let mut subdirs = Vec::new();
    for ent in rd.flatten() {
        if sh.stop.load(Ordering::Relaxed) {
            return;
        }
        let name_os = ent.file_name();
        let name = name_os.to_string_lossy();
        if !sh.opts.hidden && name.starts_with('.') {
            continue;
        }
        let Ok(mut ft) = ent.file_type() else { continue };
        let path = ent.path();
        let mut size = None;
        if ft.is_symlink() {
            if !sh.opts.follow {
                continue;
            }
            match fs::metadata(&path) {
                Ok(m) => {
                    ft = m.file_type();
                    size = Some(m.len());
                    if ft.is_dir() && !sh.visited.lock().unwrap().insert((m.dev(), m.ino())) {
                        continue; // loop
                    }
                }
                Err(_) => continue,
            }
        }
        if ft.is_dir() {
            if SKIP_DIRS.contains(&name.as_ref()) {
                continue;
            }
            let ps = path.to_string_lossy();
            if SKIP_ABS.iter().any(|a| ps == *a) {
                continue;
            }
            let rel = rel_of(sh.root, &path);
            if sh.opts.ignore.is_ignored(&rel, true) {
                continue;
            }
            subdirs.push(path);
        } else if ft.is_file() {
            let rel = rel_of(sh.root, &path);
            if let Some(g) = &sh.opts.glob {
                if !g.matches(&rel, &name) {
                    continue;
                }
            }
            if sh.opts.ignore.is_ignored(&rel, false) {
                continue;
            }
            let size = match size {
                Some(s) => s,
                None => match ent.metadata() {
                    Ok(m) => m.len(),
                    Err(_) => continue,
                },
            };
            search_file(sh, &path, &name, size, buf);
        }
    }
    if !subdirs.is_empty() {
        let mut q = sh.queue.lock().unwrap();
        q.0.extend(subdirs);
        sh.cv.notify_all();
    }
}

fn search_file(sh: &Shared, path: &Path, _name: &str, size: u64, buf: &mut Vec<u8>) {
    if size > sh.opts.max_filesize {
        return;
    }
    buf.clear();
    let Ok(f) = fs::File::open(path) else { return };
    if f.take(sh.opts.max_filesize + 1).read_to_end(buf).is_err() {
        return;
    }
    if buf.len() as u64 > sh.opts.max_filesize {
        return;
    }
    sh.files.fetch_add(1, Ordering::Relaxed);
    let head = &buf[..buf.len().min(8192)];
    if memchr::memchr(0, head).is_some() {
        return;
    }
    let hits = find_matches(&sh.opts.re, buf, usize::MAX);
    if !hits.is_empty() {
        let p = path.to_string_lossy().into_owned();
        let mut res = sh.results.lock().unwrap();
        for (line, col, text) in hits {
            if sh.count.fetch_add(1, Ordering::Relaxed) >= sh.opts.max_results {
                sh.truncated.store(true, Ordering::Relaxed);
                sh.stop.store(true, Ordering::Relaxed);
                sh.cv.notify_all();
                break;
            }
            res.push(Match { path: p.clone(), line, col, text });
        }
    }
    if buf.capacity() > 4 * 1024 * 1024 {
        *buf = Vec::with_capacity(64 * 1024);
    }
}

/// One match per line: (1-based line, 1-based byte column, line text ≤300 chars).
pub fn find_matches(re: &Regex, data: &[u8], limit: usize) -> Vec<(usize, usize, String)> {
    let mut out = Vec::new();
    let mut pos = 0;
    let mut line_no = 1;
    let mut counted_to = 0;
    while pos <= data.len() && out.len() < limit {
        let Some(m) = re.find_at(data, pos) else { break };
        let start = m.start();
        let line_start = memchr::memrchr(b'\n', &data[..start]).map(|i| i + 1).unwrap_or(0);
        let line_end = memchr::memchr(b'\n', &data[start..]).map(|i| start + i).unwrap_or(data.len());
        line_no += memchr::memchr_iter(b'\n', &data[counted_to..line_start]).count();
        counted_to = line_start;
        let mut text = String::from_utf8_lossy(&data[line_start..line_end]).into_owned();
        if text.ends_with('\r') {
            text.pop();
        }
        out.push((line_no, start - line_start + 1, util::trunc_chars(&text, 300)));
        if line_end >= data.len() {
            break;
        }
        pos = line_end + 1;
        if m.end() > pos {
            // A match spanning lines: continue after it.
            pos = m.end();
        }
    }
    out
}

pub fn build_regex(pattern: &str, fixed: bool, ignore_case: bool) -> RpcResult<Regex> {
    let pat = if fixed { regex::escape(pattern) } else { pattern.to_string() };
    RegexBuilder::new(&pat)
        .case_insensitive(ignore_case)
        .multi_line(true)
        .crlf(true)
        .unicode(true)
        .size_limit(32 * 1024 * 1024)
        .build()
        .map_err(|e| RpcError::new("invalid_pattern", e.to_string()))
}

pub fn rpc_search(ctx: &Ctx, p: &Value) -> RpcResult<Reply> {
    let t0 = Instant::now();
    let root = util::resolve_path(p_str(p, "root").unwrap_or("~"))?;
    let pattern = p_req_str(p, "pattern")?;
    let fixed = p_bool(p, "fixed").unwrap_or(false);
    let ignore_case = p_bool(p, "ignore_case").unwrap_or(false);
    let re = build_regex(pattern, fixed, ignore_case)?;
    let glob = match p_str(p, "glob") {
        Some(g) if !g.trim().is_empty() => Some(Glob::new(g).ok_or_else(|| RpcError::invalid("invalid glob"))?),
        _ => None,
    };
    if let Err(e) = fs::metadata(&root) {
        return Err(RpcError::io(&e, &root));
    }
    let ignore = if fs::metadata(&root).map(|m| m.is_dir()).unwrap_or(false) {
        Ignore::parse(&fs::read_to_string(root.join(".gitignore")).unwrap_or_default())
    } else {
        Ignore::parse("")
    };
    let opts = Opts {
        re,
        glob,
        ignore,
        hidden: p_bool(p, "hidden").unwrap_or(false),
        follow: p_bool(p, "follow").unwrap_or(false),
        max_results: p_u64(p, "max_results").unwrap_or(500).clamp(1, 20000) as usize,
        max_filesize: p_u64(p, "max_filesize").unwrap_or(2 * 1024 * 1024).clamp(1, 64 * 1024 * 1024),
    };
    let (matches, files, truncated) = search(&root, &opts, &ctx.cancel);
    let ms: Vec<Value> = matches.into_iter().map(|m| json!({"path": m.path, "line": m.line, "col": m.col, "text": m.text})).collect();
    rpc::ok(json!({
        "matches": ms,
        "files_scanned": files,
        "truncated": truncated,
        "cancelled": ctx.cancelled(),
        "elapsed_ms": t0.elapsed().as_millis() as u64,
    }))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn globs() {
        let g = Glob::new("*.rs").unwrap();
        assert!(g.matches("src/main.rs", "main.rs"));
        assert!(!g.matches("src/main.rsx", "main.rsx"));
        let g = Glob::new("*.{yml,yaml}").unwrap();
        assert!(g.matches("a/b.yaml", "b.yaml"));
        assert!(g.matches("b.yml", "b.yml"));
        let g = Glob::new("src/**/*.rs").unwrap();
        assert!(g.matches("src/a/b/c.rs", "c.rs"));
        assert!(g.matches("src/c.rs", "c.rs"));
        assert!(!g.matches("lib/c.rs", "c.rs"));
        let g = Glob::new("file[0-9].txt").unwrap();
        assert!(g.matches("file3.txt", "file3.txt"));
        assert!(!g.matches("filex.txt", "filex.txt"));
    }

    #[test]
    fn gitignore_rules() {
        let ig = Ignore::parse("# comment\ntarget/\n*.log\n/build\ndocs/generated\n!keep.log\n");
        assert!(ig.is_ignored("target", true));
        assert!(ig.is_ignored("sub/target", true));
        assert!(!ig.is_ignored("target", false), "dir-only rule");
        assert!(ig.is_ignored("a/b/x.log", false));
        assert!(!ig.is_ignored("keep.log", false), "negation");
        assert!(ig.is_ignored("build", true));
        assert!(!ig.is_ignored("src/build", true), "anchored");
        assert!(ig.is_ignored("docs/generated", true));
        assert!(!ig.is_ignored("src/main.rs", false));
    }

    #[test]
    fn match_positions() {
        let re = build_regex("fo+", false, false).unwrap();
        let data = b"alpha\nxx foo yy foo\nbar\r\nfoooo\n";
        let m = find_matches(&re, data, 100);
        assert_eq!(m, vec![(2, 4, "xx foo yy foo".to_string()), (4, 1, "foooo".to_string())]);
        let re = build_regex("BAR", false, true).unwrap();
        assert_eq!(find_matches(&re, data, 100), vec![(3, 1, "bar".to_string())]);
        let re = build_regex("a.b", true, false).unwrap();
        assert!(find_matches(&re, b"axb\na.b", 10) == vec![(2, 1, "a.b".to_string())]);
        let re = build_regex("^bar$", false, false).unwrap();
        assert_eq!(find_matches(&re, b"foo\nbar\nbaz", 10)[0].0, 2);
    }

    #[test]
    fn tree_search() {
        let d = std::env::temp_dir().join(format!("slashd-search-{}-{}", std::process::id(), util::now_ms()));
        fs::create_dir_all(d.join("src/deep")).unwrap();
        fs::create_dir_all(d.join("node_modules/x")).unwrap();
        fs::create_dir_all(d.join("target")).unwrap();
        fs::write(d.join(".gitignore"), "target/\n").unwrap();
        fs::write(d.join("src/a.rs"), "fn needle() {}\n").unwrap();
        fs::write(d.join("src/deep/b.txt"), "no\nNEEDLE here\n").unwrap();
        fs::write(d.join("node_modules/x/c.js"), "needle").unwrap();
        fs::write(d.join("target/d.rs"), "needle").unwrap();
        fs::write(d.join("bin.dat"), b"needle\x00\x01").unwrap();
        fs::write(d.join(".hidden"), "needle").unwrap();
        for i in 0..200 {
            fs::write(d.join(format!("src/f{}.txt", i)), "nothing to see\n").unwrap();
        }
        let opts = Opts {
            re: build_regex("needle", false, true).unwrap(),
            glob: None,
            ignore: Ignore::parse(&fs::read_to_string(d.join(".gitignore")).unwrap()),
            hidden: false,
            follow: false,
            max_results: 100,
            max_filesize: 1 << 20,
        };
        let cancel = AtomicBool::new(false);
        let (m, files, trunc) = search(&d, &opts, &cancel);
        let paths: Vec<String> = m.iter().map(|m| rel_of(&d, Path::new(&m.path))).collect();
        assert_eq!(paths, vec!["src/a.rs", "src/deep/b.txt"]);
        assert_eq!(m[1].line, 2);
        assert!(!trunc);
        assert!(files >= 202);

        let opts2 = Opts { glob: Glob::new("*.txt"), max_results: 1, ..opts };
        let (m, _, trunc) = search(&d, &opts2, &cancel);
        assert_eq!(m.len(), 1);
        assert!(!trunc || m.len() == 1);
        let _ = fs::remove_dir_all(&d);
    }
}
