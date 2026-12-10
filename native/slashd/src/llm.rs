//! The sentinel's AI investigator: a small read-only tool loop against the
//! user's own LLM provider (Anthropic Messages API or OpenAI-compatible Chat
//! Completions), over HTTPS via curl. Everything sent is redacted first.

use crate::cmdpolicy;
use crate::http;
use crate::redact::redact;
use crate::report;
use crate::rpc;
use crate::util;
use serde_json::{json, Value};
use std::path::PathBuf;
use std::sync::atomic::AtomicBool;
use std::sync::Arc;
use std::time::Duration;

pub const DEFAULT_ANTHROPIC_MODEL: &str = "claude-opus-5-5";
pub const DEFAULT_OPENAI_MODEL: &str = "gpt-5";
const TOOL_RESULT_CAP: usize = 16 * 1024;

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Provider {
    Anthropic,
    OpenAi,
}

impl Provider {
    pub fn name(self) -> &'static str {
        match self {
            Provider::Anthropic => "anthropic",
            Provider::OpenAi => "openai",
        }
    }
}

#[derive(Clone, Debug)]
pub struct AiConfig {
    pub enabled: bool,
    pub provider: Provider,
    pub base_url: Option<String>,
    pub model: String,
    pub key_file: PathBuf,
    pub max_rounds: u32,
    pub timeout_s: u64,
}

impl AiConfig {
    pub fn parse(v: Option<&Value>) -> Result<AiConfig, String> {
        let empty = json!({});
        let v = match v {
            None | Some(Value::Null) => &empty,
            Some(x) if x.is_object() => x,
            _ => return Err("ai: must be an object".into()),
        };
        let provider = match v.get("provider").and_then(|x| x.as_str()).unwrap_or("anthropic") {
            "anthropic" => Provider::Anthropic,
            "openai" => Provider::OpenAi,
            _ => return Err("ai.provider: must be \"anthropic\" or \"openai\"".into()),
        };
        let base_url = v.get("base_url").and_then(|x| x.as_str()).map(|s| s.trim().trim_end_matches('/').to_string()).filter(|s| !s.is_empty());
        if let Some(b) = &base_url {
            if !(b.starts_with("https://") || b.starts_with("http://")) {
                return Err("ai.base_url: must be an http(s) URL".into());
            }
        }
        let model = v.get("model").and_then(|x| x.as_str()).map(|s| s.trim().to_string()).filter(|s| !s.is_empty()).unwrap_or_else(|| {
            match provider {
                Provider::Anthropic => DEFAULT_ANTHROPIC_MODEL,
                Provider::OpenAi => DEFAULT_OPENAI_MODEL,
            }
            .to_string()
        });
        let key_file = match v.get("key_file").and_then(|x| x.as_str()) {
            Some(p) if !p.trim().is_empty() => util::resolve_path(p.trim()).map_err(|e| format!("ai.key_file: {}", e.message))?,
            _ => util::slash_dir().join("ai.key"),
        };
        Ok(AiConfig {
            enabled: v.get("enabled").and_then(|x| x.as_bool()).unwrap_or(false),
            provider,
            base_url,
            model,
            key_file,
            max_rounds: v.get("max_rounds").and_then(|x| x.as_u64()).unwrap_or(4).clamp(1, 10) as u32,
            timeout_s: v.get("timeout_s").and_then(|x| x.as_u64()).unwrap_or(120).clamp(10, 600),
        })
    }

    fn endpoint(&self) -> String {
        let base = self.base_url.clone().unwrap_or_else(|| match self.provider {
            Provider::Anthropic => "https://api.anthropic.com".into(),
            Provider::OpenAi => "https://api.openai.com".into(),
        });
        let base = base.trim_end_matches('/').trim_end_matches("/v1").to_string();
        match self.provider {
            Provider::Anthropic => format!("{}/v1/messages", base),
            Provider::OpenAi => format!("{}/v1/chat/completions", base),
        }
    }

    /// The API key (trimmed). Repairs the file mode to 0600.
    pub fn key(&self) -> Result<Option<String>, String> {
        util::ensure_private(&self.key_file);
        match std::fs::read_to_string(&self.key_file) {
            Ok(s) if !s.trim().is_empty() => Ok(Some(s.trim().to_string())),
            _ if self.provider == Provider::OpenAi && self.base_url.is_some() => Ok(None), // e.g. a local Ollama
            _ => Err(format!("no API key: write it to {} (mode 0600)", self.key_file.display())),
        }
    }

    /// Server-side refusal fallbacks for current Claude models on the first-party API.
    fn use_fallbacks(&self) -> bool {
        self.provider == Provider::Anthropic
            && self.base_url.as_deref().map_or(true, |b| b.contains("api.anthropic.com"))
            && ["claude-opus-5-5", "claude-opus-5", "claude-fable-5-1", "claude-fable-5-2", "claude-sonnet-5-5"].contains(&self.model.as_str())
    }
}

// ---------------------------------------------------------------------------
// Tools offered to the model (all read-only)

pub fn tool_specs() -> Vec<(&'static str, &'static str, Value)> {
    vec![
        (
            "run",
            "Run one read-only diagnostic command on the server (no shell). Allowed: cat/head/tail/grep/ls/ps/ss/df/free/uptime/journalctl/systemctl status|show|is-*|list-*/docker ps|logs|inspect|stats --no-stream/nginx -t/ip … show/git log|status|diff and similar. Pipes between allowed programs work; redirects, ';', '&&', '$(...)', backticks, variables and sudo are rejected. 20 s timeout, output capped.",
            json!({"type":"object","properties":{"cmd":{"type":"string","description":"The command, e.g. \"journalctl -u nginx -n 100 --no-pager\""}},"required":["cmd"],"additionalProperties":false}),
        ),
        (
            "read_file",
            "Read a text file (up to 64 KiB; set tail=true to read the end of a large file such as a log). Secret-looking files (.env, keys, credentials) are refused.",
            json!({"type":"object","properties":{"path":{"type":"string"},"tail":{"type":"boolean"}},"required":["path"],"additionalProperties":false}),
        ),
        (
            "log_patterns",
            "Cluster recent log lines into templates with counts (errors first). source.kind is journal (optional unit), file (path) or docker (container).",
            json!({"type":"object","properties":{"source":{"type":"object","properties":{"kind":{"type":"string","enum":["journal","file","docker"]},"unit":{"type":"string"},"path":{"type":"string"},"container":{"type":"string"}},"required":["kind"]},"since_minutes":{"type":"integer","minimum":1,"maximum":1440}},"required":["source"],"additionalProperties":false}),
        ),
        (
            "timeline",
            "Recent change/events timeline: deploys, config changes, package upgrades, service starts/failures, container events, OOM kills, reboots, logins.",
            json!({"type":"object","properties":{"since_minutes":{"type":"integer","minimum":1,"maximum":1440}},"additionalProperties":false}),
        ),
    ]
}

fn cap(s: String) -> String {
    if s.len() <= TOOL_RESULT_CAP {
        return s;
    }
    let mut cut = TOOL_RESULT_CAP;
    while !s.is_char_boundary(cut) {
        cut -= 1;
    }
    format!("{}\n… [output truncated at {} bytes]", &s[..cut], TOOL_RESULT_CAP)
}

/// Execute a tool. Returns (text, is_error). Output is redacted.
pub fn exec_tool(name: &str, input: &Value) -> (String, bool) {
    let r = match name {
        "run" => tool_run(input),
        "read_file" => tool_read_file(input),
        "log_patterns" => {
            let since = input.get("since_minutes").and_then(|x| x.as_u64()).unwrap_or(180).clamp(1, 1440);
            rpc::call_local("logs.patterns", json!({"source": input.get("source"), "lines": 5000, "since_minutes": since, "limit": 40}), Arc::new(AtomicBool::new(false)))
                .map(|v| report::patterns(&v, 40))
                .map_err(|e| format!("{}: {}", e.code, e.message))
        }
        "timeline" => {
            let since = input.get("since_minutes").and_then(|x| x.as_u64()).unwrap_or(180).clamp(1, 1440);
            rpc::call_local("timeline", json!({"since_minutes": since, "limit": 300}), Arc::new(AtomicBool::new(false)))
                .map(|v| report::timeline(v.get("events").and_then(|e| e.as_array()).map(|a| a.as_slice()).unwrap_or(&[]), 150))
                .map_err(|e| format!("{}: {}", e.code, e.message))
        }
        _ => Err(format!("unknown tool '{}'", name)),
    };
    match r {
        Ok(t) => (cap(redact(&t)), false),
        Err(e) => (cap(redact(&e)), true),
    }
}

fn tool_run(input: &Value) -> Result<String, String> {
    let cmd = input.get("cmd").and_then(|x| x.as_str()).ok_or("missing 'cmd'")?;
    let stages = cmdpolicy::validate(cmd).map_err(|e| format!("refused: {}", e))?;
    let o = cmdpolicy::run(&stages, Duration::from_secs(20), 48 * 1024)?;
    let mut t = format!("$ {}\n", cmd);
    t.push_str(&o.stdout);
    if !o.stderr.trim().is_empty() {
        t.push_str(&format!("\n[stderr]\n{}", util::trunc_chars(o.stderr.trim(), 4000)));
    }
    t.push_str(&format!("\n[exit {}{}]", o.exit.map(|c| c.to_string()).unwrap_or_else(|| "?".into()), if o.timed_out { ", timed out" } else { "" }));
    Ok(t)
}

fn tool_read_file(input: &Value) -> Result<String, String> {
    use std::io::{Read, Seek, SeekFrom};
    let p = input.get("path").and_then(|x| x.as_str()).ok_or("missing 'path'")?;
    let path = util::resolve_path(p).map_err(|e| e.message)?;
    let ps = path.to_string_lossy();
    if cmdpolicy::sensitive_path(&ps) || ps.starts_with("/proc/") && ps.ends_with("/environ") {
        return Err(format!("refused: {} looks like a secret", ps));
    }
    let mut f = std::fs::File::open(&path).map_err(|e| format!("{}: {}", ps, e))?;
    let md = f.metadata().map_err(|e| e.to_string())?;
    if md.is_dir() {
        return Err(format!("{} is a directory (use run with ls)", ps));
    }
    const MAX: u64 = 64 * 1024;
    let tail = input.get("tail").and_then(|x| x.as_bool()).unwrap_or(false);
    if tail && md.len() > MAX {
        let _ = f.seek(SeekFrom::Start(md.len() - MAX));
    }
    let mut buf = Vec::new();
    f.take(MAX).read_to_end(&mut buf).map_err(|e| e.to_string())?;
    if buf.iter().take(8192).any(|&b| b == 0) {
        return Err(format!("{} is a binary file", ps));
    }
    let mut t = String::from_utf8_lossy(&buf).into_owned();
    if md.len() > MAX {
        t = format!("[{} of {} bytes, {}]\n{}", MAX, md.len(), if tail { "last part" } else { "first part" }, t);
    }
    Ok(t)
}

// ---------------------------------------------------------------------------
// Provider wire formats

#[derive(Debug, Clone, PartialEq)]
pub struct ToolCall {
    pub id: String,
    pub name: String,
    pub input: Value,
}

#[derive(Debug, PartialEq)]
pub enum Step {
    Tools(Vec<ToolCall>, String),
    Final(String),
}

pub fn anthropic_body(model: &str, system: &str, messages: &[Value], last_round: bool, fallbacks: bool) -> Value {
    let tools: Vec<Value> = tool_specs().into_iter().map(|(n, d, s)| json!({"name": n, "description": d, "input_schema": s})).collect();
    let mut b = json!({
        "model": model,
        "max_tokens": 16000,
        "system": system,
        "tools": tools,
        "tool_choice": {"type": if last_round { "none" } else { "auto" }},
        "messages": messages,
    });
    if fallbacks {
        b["fallbacks"] = json!("default");
    }
    b
}

/// Parse a Messages API response into (assistant message to append, step).
pub fn parse_anthropic(resp: &Value) -> Result<(Value, Step), String> {
    if let Some(e) = resp.get("error") {
        return Err(format!("{}: {}", e.get("type").and_then(|x| x.as_str()).unwrap_or("error"), e.get("message").and_then(|x| x.as_str()).unwrap_or("")));
    }
    let content = resp.get("content").and_then(|c| c.as_array()).ok_or("response has no content")?;
    let stop = resp.get("stop_reason").and_then(|x| x.as_str()).unwrap_or("");
    if stop == "refusal" {
        return Err("the model declined to answer (stop_reason: refusal)".into());
    }
    let mut text = String::new();
    let mut calls = Vec::new();
    for b in content {
        match b.get("type").and_then(|x| x.as_str()) {
            Some("text") => text.push_str(b.get("text").and_then(|x| x.as_str()).unwrap_or("")),
            Some("tool_use") => calls.push(ToolCall {
                id: b.get("id").and_then(|x| x.as_str()).unwrap_or("").to_string(),
                name: b.get("name").and_then(|x| x.as_str()).unwrap_or("").to_string(),
                input: b.get("input").cloned().unwrap_or_else(|| json!({})),
            }),
            _ => {}
        }
    }
    // Thinking and other blocks are passed back unchanged.
    let assistant = json!({"role": "assistant", "content": content});
    if !calls.is_empty() && stop == "tool_use" {
        Ok((assistant, Step::Tools(calls, text)))
    } else {
        Ok((assistant, Step::Final(text)))
    }
}

pub fn anthropic_results(results: &[(String, String, bool)], nudge: Option<&str>) -> Value {
    let mut content: Vec<Value> = results.iter().map(|(id, text, err)| json!({"type": "tool_result", "tool_use_id": id, "content": text, "is_error": err})).collect();
    if let Some(n) = nudge {
        content.push(json!({"type": "text", "text": n}));
    }
    json!({"role": "user", "content": content})
}

pub fn openai_body(model: &str, system: &str, messages: &[Value], last_round: bool) -> Value {
    let mut msgs = vec![json!({"role": "system", "content": system})];
    msgs.extend_from_slice(messages);
    let mut b = json!({"model": model, "messages": msgs});
    if !last_round {
        let tools: Vec<Value> = tool_specs().into_iter().map(|(n, d, s)| json!({"type": "function", "function": {"name": n, "description": d, "parameters": s}})).collect();
        b["tools"] = json!(tools);
        b["tool_choice"] = json!("auto");
    }
    b
}

pub fn parse_openai(resp: &Value) -> Result<(Value, Step), String> {
    if let Some(e) = resp.get("error") {
        let msg = e.get("message").and_then(|x| x.as_str()).map(String::from).unwrap_or_else(|| e.to_string());
        return Err(msg);
    }
    let choice = resp.pointer("/choices/0").ok_or("response has no choices")?;
    let msg = choice.get("message").ok_or("response has no message")?;
    let text = msg.get("content").and_then(|x| x.as_str()).unwrap_or("").to_string();
    let mut calls = Vec::new();
    for tc in msg.get("tool_calls").and_then(|x| x.as_array()).into_iter().flatten() {
        let args = tc.pointer("/function/arguments");
        let input = match args {
            Some(Value::String(s)) => serde_json::from_str(s).unwrap_or_else(|_| json!({"_invalid_json": s})),
            Some(v @ Value::Object(_)) => v.clone(),
            _ => json!({}),
        };
        calls.push(ToolCall {
            id: tc.get("id").and_then(|x| x.as_str()).unwrap_or("").to_string(),
            name: tc.pointer("/function/name").and_then(|x| x.as_str()).unwrap_or("").to_string(),
            input,
        });
    }
    let mut assistant = json!({"role": "assistant", "content": msg.get("content").cloned().unwrap_or(Value::Null)});
    if let Some(tc) = msg.get("tool_calls").filter(|t| t.as_array().map_or(false, |a| !a.is_empty())) {
        assistant["tool_calls"] = tc.clone();
    }
    if calls.is_empty() {
        if choice.get("finish_reason").and_then(|x| x.as_str()) == Some("content_filter") {
            return Err("the provider filtered the response (content_filter)".into());
        }
        Ok((assistant, Step::Final(text)))
    } else {
        Ok((assistant, Step::Tools(calls, text)))
    }
}

pub fn openai_results(results: &[(String, String, bool)]) -> Vec<Value> {
    results.iter().map(|(id, text, err)| json!({"role": "tool", "tool_call_id": id, "content": if *err { format!("ERROR: {}", text) } else { text.clone() }})).collect()
}

// ---------------------------------------------------------------------------
// Final answer

#[derive(Debug, Clone, PartialEq, Default)]
pub struct Diagnosis {
    pub summary: String,
    pub likely_cause: String,
    pub evidence: Vec<String>,
    pub fix_description: String,
    pub fix_commands: Vec<String>,
    pub fix_risk: String,
    pub confidence: Option<f64>,
}

fn as_text(v: Option<&Value>) -> String {
    match v {
        Some(Value::String(s)) => s.trim().to_string(),
        Some(Value::Null) | None => String::new(),
        Some(o) => o.to_string(),
    }
}

fn as_list(v: Option<&Value>) -> Vec<String> {
    match v {
        Some(Value::Array(a)) => a.iter().map(|x| as_text(Some(x))).filter(|s| !s.is_empty()).take(30).map(|s| util::trunc_chars(&s, 1000)).collect(),
        Some(Value::String(s)) if !s.trim().is_empty() => vec![s.trim().to_string()],
        _ => Vec::new(),
    }
}

/// Parse the model's final answer: JSON (optionally in a code fence, or with
/// prose around it); falls back to the text as the summary.
pub fn parse_diagnosis(text: &str) -> Diagnosis {
    let t = text.trim();
    let candidate = match (t.find('{'), t.rfind('}')) {
        (Some(a), Some(b)) if b > a => Some(&t[a..=b]),
        _ => None,
    };
    if let Some(v) = candidate.and_then(|c| serde_json::from_str::<Value>(c).ok()).filter(|v| v.is_object()) {
        let fix = v.get("suggested_fix");
        let (desc, cmds, risk) = match fix {
            Some(Value::Object(_)) => {
                let f = fix.unwrap();
                (as_text(f.get("description")), as_list(f.get("commands")), as_text(f.get("risk")).to_ascii_lowercase())
            }
            Some(Value::String(s)) => (s.clone(), Vec::new(), String::new()),
            _ => (String::new(), Vec::new(), String::new()),
        };
        let confidence = match v.get("confidence") {
            Some(Value::Number(n)) => n.as_f64(),
            Some(Value::String(s)) => s.trim().trim_end_matches('%').parse::<f64>().ok(),
            _ => None,
        }
        .map(|c| if c > 1.0 { c / 100.0 } else { c })
        .map(|c| (c.clamp(0.0, 1.0) * 100.0).round() / 100.0);
        let summary = as_text(v.get("summary"));
        return Diagnosis {
            summary: util::trunc_chars(if summary.is_empty() { t } else { &summary }, 4000),
            likely_cause: util::trunc_chars(&as_text(v.get("likely_cause")), 4000),
            evidence: as_list(v.get("evidence")),
            fix_description: util::trunc_chars(&desc, 4000),
            fix_commands: cmds,
            fix_risk: if ["low", "medium", "high"].contains(&risk.as_str()) { risk } else if desc.is_empty() { String::new() } else { "medium".into() },
            confidence,
        };
    }
    Diagnosis { summary: util::trunc_chars(t, 4000), ..Default::default() }
}

// ---------------------------------------------------------------------------
// Loop

pub const SYSTEM_PROMPT: &str = "You are an experienced SRE investigating an alert on a Linux server, on behalf of the on-call engineer who will read your answer on their phone. \
You have read-only tools; you cannot and must not change the system. Use the tools to confirm or rule out hypotheses: check the logs, the recent timeline (deploys, config changes, restarts) and the current state. \
Be concrete and cite what you saw. Secrets in tool output are redacted as [REDACTED]; never ask for them. \
When done, reply with ONLY a JSON object, no prose: {\"summary\": \"1-3 sentences\", \"likely_cause\": \"…\", \"evidence\": [\"quote or paraphrase a specific log line / timeline event / metric, with its time\"], \"suggested_fix\": {\"description\": \"…\", \"commands\": [\"exact commands the engineer could run\"], \"risk\": \"low|medium|high\"}, \"confidence\": 0.0-1.0}. \
The fix is only a suggestion for a human; prefer the least risky step that resolves or mitigates the problem.";

pub const FINAL_NUDGE: &str = "That was the last tool round. Reply now with only the final JSON object.";

/// Transport: request body → parsed response JSON.
pub type Transport<'a> = dyn FnMut(&Value) -> Result<Value, String> + 'a;
pub type ToolExec<'a> = dyn FnMut(&str, &Value) -> (String, bool) + 'a;

/// Run the tool loop. Returns the diagnosis and the number of tool rounds used.
pub fn run_loop(cfg: &AiConfig, context: &str, send: &mut Transport, exec: &mut ToolExec, cancel: &AtomicBool) -> Result<(Diagnosis, u32), String> {
    let mut messages: Vec<Value> = vec![json!({"role": "user", "content": context})];
    let fallbacks = cfg.use_fallbacks();
    let mut rounds = 0u32;
    loop {
        if cancel.load(std::sync::atomic::Ordering::Relaxed) {
            return Err("cancelled".into());
        }
        let last = rounds >= cfg.max_rounds;
        let body = match cfg.provider {
            Provider::Anthropic => anthropic_body(&cfg.model, SYSTEM_PROMPT, &messages, last, fallbacks),
            Provider::OpenAi => openai_body(&cfg.model, SYSTEM_PROMPT, &messages, last),
        };
        let resp = send(&body)?;
        let (assistant, step) = match cfg.provider {
            Provider::Anthropic => parse_anthropic(&resp)?,
            Provider::OpenAi => parse_openai(&resp)?,
        };
        messages.push(assistant);
        match step {
            Step::Final(text) => return Ok((parse_diagnosis(&text), rounds)),
            Step::Tools(calls, text) => {
                if last {
                    // Some compatible servers ignore tool_choice none.
                    if text.trim().is_empty() {
                        return Err("the model kept calling tools and never answered".into());
                    }
                    return Ok((parse_diagnosis(&text), rounds));
                }
                rounds += 1;
                let results: Vec<(String, String, bool)> = calls
                    .iter()
                    .take(8)
                    .map(|c| {
                        crate::log!("investigator tool {} {}", c.name, util::trunc_chars(&c.input.to_string(), 200));
                        let (t, e) = exec(&c.name, &c.input);
                        (c.id.clone(), t, e)
                    })
                    .chain(calls.iter().skip(8).map(|c| (c.id.clone(), "skipped: at most 8 tool calls per round".to_string(), true)))
                    .collect();
                let nudge = if rounds >= cfg.max_rounds { Some(FINAL_NUDGE) } else { None };
                match cfg.provider {
                    Provider::Anthropic => messages.push(anthropic_results(&results, nudge)),
                    Provider::OpenAi => {
                        messages.extend(openai_results(&results));
                        if let Some(n) = nudge {
                            messages.push(json!({"role": "user", "content": n}));
                        }
                    }
                }
            }
        }
    }
}

/// The real transport: POST via curl with retries for 429/5xx/network errors.
pub fn http_transport(cfg: &AiConfig, key: Option<String>) -> impl FnMut(&Value) -> Result<Value, String> + '_ {
    let mut fallbacks_ok = true;
    move |body: &Value| {
        let url = cfg.endpoint();
        let mut body = body.clone();
        let mut last_err = String::new();
        for attempt in 0..3u64 {
            if attempt > 0 {
                std::thread::sleep(Duration::from_secs(if attempt == 1 { 3 } else { 10 }));
            }
            let mut headers = vec![("Content-Type".to_string(), "application/json".to_string())];
            match cfg.provider {
                Provider::Anthropic => {
                    if let Some(k) = &key {
                        headers.push(("x-api-key".into(), k.clone()));
                    }
                    headers.push(("anthropic-version".into(), "2023-06-01".into()));
                    if body.get("fallbacks").is_some() {
                        if fallbacks_ok {
                            headers.push(("anthropic-beta".into(), "server-side-fallback-2026-07-01".into()));
                        } else if let Some(o) = body.as_object_mut() {
                            o.remove("fallbacks");
                        }
                    }
                }
                Provider::OpenAi => {
                    if let Some(k) = &key {
                        headers.push(("Authorization".into(), format!("Bearer {}", k)));
                    }
                }
            }
            let req = http::Request {
                method: "POST",
                url: &url,
                headers,
                body: Some(body.to_string().into_bytes()),
                timeout: Duration::from_secs(cfg.timeout_s),
                follow: false,
                max_body: 8 << 20,
            };
            match http::request(&req) {
                Ok(r) => {
                    let v: Value = serde_json::from_slice(&r.body).unwrap_or_else(|_| json!({"error": {"type": "bad_response", "message": util::trunc_chars(&r.text(), 300)}}));
                    if r.ok() {
                        return Ok(v);
                    }
                    let msg = v.pointer("/error/message").and_then(|x| x.as_str()).unwrap_or("").to_string();
                    last_err = format!("{} HTTP {}: {}", cfg.provider.name(), r.status, util::trunc_chars(&msg, 300));
                    if r.status == 400 && fallbacks_ok && body.get("fallbacks").is_some() && (msg.contains("fallback") || msg.contains("beta")) {
                        fallbacks_ok = false; // the account/endpoint does not accept it: retry without
                        continue;
                    }
                    if !(r.status == 429 || r.status == 408 || r.status >= 500) {
                        return Err(last_err);
                    }
                }
                Err(e) => {
                    last_err = format!("{}: {}", e.code, e.message);
                    if e.code == "unavailable" || e.code == "invalid_params" {
                        return Err(last_err);
                    }
                }
            }
        }
        Err(last_err)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn cfg(p: Provider) -> AiConfig {
        AiConfig { enabled: true, provider: p, base_url: None, model: "m".into(), key_file: "/nonexistent".into(), max_rounds: 2, timeout_s: 30 }
    }

    const ANTHROPIC_TOOL_USE: &str = r#"{"id":"msg_1","type":"message","role":"assistant","model":"claude-opus-5-5",
      "content":[{"type":"thinking","thinking":"","signature":"sig"},{"type":"text","text":"Checking nginx."},
                 {"type":"tool_use","id":"toolu_1","name":"run","input":{"cmd":"systemctl status nginx"}},
                 {"type":"tool_use","id":"toolu_2","name":"timeline","input":{"since_minutes":60}}],
      "stop_reason":"tool_use","usage":{"input_tokens":10,"output_tokens":20}}"#;
    const ANTHROPIC_FINAL: &str = r#"{"id":"msg_2","type":"message","role":"assistant","content":[{"type":"text","text":"```json\n{\"summary\":\"nginx died after a config change\",\"likely_cause\":\"bad upstream block\",\"evidence\":[\"12:01 config_change /etc/nginx/nginx.conf\",\"12:02 nginx.service failed\"],\"suggested_fix\":{\"description\":\"restore the previous config\",\"commands\":[\"nginx -t\",\"systemctl restart nginx\"],\"risk\":\"low\"},\"confidence\":0.8}\n```"}],"stop_reason":"end_turn"}"#;

    #[test]
    fn anthropic_round_trip() {
        let v: Value = serde_json::from_str(ANTHROPIC_TOOL_USE).unwrap();
        let (assistant, step) = parse_anthropic(&v).unwrap();
        // Thinking block passed back verbatim.
        assert_eq!(assistant["content"][0]["type"], "thinking");
        assert_eq!(assistant["content"][0]["signature"], "sig");
        let Step::Tools(calls, text) = step else { panic!() };
        assert_eq!(text, "Checking nginx.");
        assert_eq!(calls[0], ToolCall { id: "toolu_1".into(), name: "run".into(), input: json!({"cmd":"systemctl status nginx"}) });
        let r = anthropic_results(&[("toolu_1".into(), "active".into(), false), ("toolu_2".into(), "boom".into(), true)], Some(FINAL_NUDGE));
        assert_eq!(r["role"], "user");
        assert_eq!(r["content"][0], json!({"type":"tool_result","tool_use_id":"toolu_1","content":"active","is_error":false}));
        assert_eq!(r["content"][1]["is_error"], true);
        assert_eq!(r["content"][2]["type"], "text");
        let b = anthropic_body("claude-opus-5-5", "sys", &[json!({"role":"user","content":"x"})], false, true);
        assert_eq!(b["tools"][0]["input_schema"]["type"], "object");
        assert_eq!(b["tool_choice"]["type"], "auto");
        assert_eq!(b["fallbacks"], "default");
        assert!(b.get("thinking").is_none());
        assert_eq!(anthropic_body("m", "s", &[], true, false)["tool_choice"]["type"], "none");
        let (_, step) = parse_anthropic(&serde_json::from_str(ANTHROPIC_FINAL).unwrap()).unwrap();
        let Step::Final(t) = step else { panic!() };
        let d = parse_diagnosis(&t);
        assert_eq!(d.summary, "nginx died after a config change");
        assert_eq!(d.fix_commands, vec!["nginx -t", "systemctl restart nginx"]);
        assert_eq!(d.fix_risk, "low");
        assert_eq!(d.confidence, Some(0.8));
        assert!(parse_anthropic(&json!({"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key"}})).unwrap_err().contains("invalid x-api-key"));
        assert!(parse_anthropic(&json!({"content":[],"stop_reason":"refusal"})).is_err());
    }

    #[test]
    fn openai_round_trip() {
        let v = json!({"id":"c1","choices":[{"index":0,"finish_reason":"tool_calls","message":{"role":"assistant","content":null,
            "tool_calls":[{"id":"call_1","type":"function","function":{"name":"read_file","arguments":"{\"path\":\"/var/log/nginx/error.log\",\"tail\":true}"}},
                          {"id":"call_2","type":"function","function":{"name":"run","arguments":"not json"}}]}}]});
        let (assistant, step) = parse_openai(&v).unwrap();
        assert_eq!(assistant["tool_calls"][0]["id"], "call_1");
        let Step::Tools(calls, _) = step else { panic!() };
        assert_eq!(calls[0].input, json!({"path":"/var/log/nginx/error.log","tail":true}));
        assert!(calls[1].input.get("_invalid_json").is_some());
        let r = openai_results(&[("call_1".into(), "ok".into(), false), ("call_2".into(), "bad".into(), true)]);
        assert_eq!(r[0], json!({"role":"tool","tool_call_id":"call_1","content":"ok"}));
        assert_eq!(r[1]["content"], "ERROR: bad");
        let b = openai_body("gpt-5", "sys", &[json!({"role":"user","content":"x"})], false);
        assert_eq!(b["messages"][0]["role"], "system");
        assert_eq!(b["tools"][0]["type"], "function");
        assert_eq!(b["tools"][0]["function"]["parameters"]["type"], "object");
        assert!(openai_body("gpt-5", "sys", &[], true).get("tools").is_none());
        let fin = json!({"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"Summary only, no JSON."}}]});
        let (_, step) = parse_openai(&fin).unwrap();
        assert_eq!(step, Step::Final("Summary only, no JSON.".into()));
        assert_eq!(parse_openai(&json!({"error":{"message":"Incorrect API key"}})).unwrap_err(), "Incorrect API key");
    }

    #[test]
    fn loop_with_canned_transport() {
        for p in [Provider::Anthropic, Provider::OpenAi] {
            let c = cfg(p);
            let mut calls = 0;
            let mut sent: Vec<Value> = Vec::new();
            let mut send = |b: &Value| -> Result<Value, String> {
                sent.push(b.clone());
                calls += 1;
                Ok(match (p, calls) {
                    (Provider::Anthropic, 1) => serde_json::from_str(ANTHROPIC_TOOL_USE).unwrap(),
                    (Provider::Anthropic, _) => serde_json::from_str(ANTHROPIC_FINAL).unwrap(),
                    (Provider::OpenAi, 1) => json!({"choices":[{"finish_reason":"tool_calls","message":{"role":"assistant","content":null,"tool_calls":[{"id":"call_1","type":"function","function":{"name":"run","arguments":"{\"cmd\":\"uptime\"}"}}]}}]}),
                    (Provider::OpenAi, _) => json!({"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"{\"summary\":\"fine\",\"confidence\":\"70%\"}"}}]}),
                })
            };
            let mut ran = Vec::new();
            let mut exec = |n: &str, _i: &Value| {
                ran.push(n.to_string());
                ("ok".to_string(), false)
            };
            let (d, rounds) = run_loop(&c, "ctx", &mut send, &mut exec, &AtomicBool::new(false)).unwrap();
            assert_eq!(rounds, 1);
            assert!(!d.summary.is_empty());
            assert!(!ran.is_empty());
            // The second request carries the assistant turn and the tool results.
            let second = &sent[1];
            match p {
                Provider::Anthropic => {
                    let m = second["messages"].as_array().unwrap();
                    assert_eq!(m[1]["role"], "assistant");
                    assert_eq!(m[2]["content"][0]["type"], "tool_result");
                }
                Provider::OpenAi => {
                    let m = second["messages"].as_array().unwrap();
                    assert_eq!(m[2]["tool_calls"][0]["id"], "call_1");
                    assert_eq!(m[3]["role"], "tool");
                    assert_eq!(d.confidence, Some(0.7));
                }
            }
        }
    }

    #[test]
    fn loop_stops_after_max_rounds() {
        let c = cfg(Provider::Anthropic);
        let mut n = 0;
        let mut send = |b: &Value| -> Result<Value, String> {
            n += 1;
            if b["tool_choice"]["type"] == "none" {
                return Ok(json!({"content":[{"type":"text","text":"gave up"}],"stop_reason":"end_turn"}));
            }
            Ok(serde_json::from_str(ANTHROPIC_TOOL_USE).unwrap())
        };
        let mut exec = |_: &str, _: &Value| ("x".to_string(), false);
        let (d, rounds) = run_loop(&c, "ctx", &mut send, &mut exec, &AtomicBool::new(false)).unwrap();
        assert_eq!(rounds, 2);
        assert_eq!(n, 3);
        assert_eq!(d.summary, "gave up");
    }

    #[test]
    fn diagnosis_fallbacks() {
        assert_eq!(parse_diagnosis("plain words").summary, "plain words");
        let d = parse_diagnosis("Here you go: {\"summary\":\"s\",\"evidence\":\"one\",\"suggested_fix\":\"do x\",\"confidence\":2}");
        assert_eq!(d.evidence, vec!["one"]);
        assert_eq!(d.fix_description, "do x");
        assert_eq!(d.fix_risk, "medium");
        assert_eq!(d.confidence, Some(0.02));
    }

    #[test]
    fn config_parse() {
        let c = AiConfig::parse(Some(&json!({"enabled":true,"provider":"openai","base_url":"https://openrouter.ai/api/v1/"}))).unwrap();
        assert_eq!(c.model, "gpt-5");
        assert_eq!(c.endpoint(), "https://openrouter.ai/api/v1/chat/completions");
        let c = AiConfig::parse(None).unwrap();
        assert!(!c.enabled);
        assert_eq!(c.model, "claude-opus-5-5");
        assert_eq!(c.endpoint(), "https://api.anthropic.com/v1/messages");
        assert!(c.use_fallbacks());
        assert!(AiConfig::parse(Some(&json!({"provider":"gemini"}))).is_err());
    }
}
