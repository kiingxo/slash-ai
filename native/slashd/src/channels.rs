//! Notification channels. Request shapes are ported 1:1 from the app's
//! `lib/ops/alerts/channel_payloads.dart` so a sentinel message looks the same
//! as one sent by the phone or the shell watchdog.

use crate::http;
use crate::util;
use serde_json::{json, Value};
use std::time::Duration;

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum Severity {
    Info,
    Warning,
    Critical,
}

impl Severity {
    pub fn parse(s: &str) -> Option<Severity> {
        match s {
            "info" => Some(Severity::Info),
            "warning" => Some(Severity::Warning),
            "critical" => Some(Severity::Critical),
            _ => None,
        }
    }
    pub fn name(self) -> &'static str {
        match self {
            Severity::Info => "info",
            Severity::Warning => "warning",
            Severity::Critical => "critical",
        }
    }
    pub fn label(self) -> &'static str {
        match self {
            Severity::Info => "INFO",
            Severity::Warning => "WARNING",
            Severity::Critical => "CRITICAL",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum State {
    Firing,
    Resolved,
    Test,
}

impl State {
    pub fn name(self) -> &'static str {
        match self {
            State::Firing => "firing",
            State::Resolved => "resolved",
            State::Test => "test",
        }
    }
}

#[derive(Clone, Debug)]
pub struct Message {
    pub state: State,
    pub severity: Severity,
    pub title: String,
    pub text: String,
    pub server: String,
    pub rule: String,
    pub value: String,
    /// ISO-8601 UTC.
    pub at: String,
    pub dedup_key: String,
}

/// "[CRITICAL] web-1: Disk / > 85%" / "[RESOLVED] …" (Dart `AlertMessage.titleFor`).
pub fn title_for(state: State, sev: Severity, server: &str, rule: &str) -> String {
    let tag = match state {
        State::Firing => sev.label(),
        State::Resolved => "RESOLVED",
        State::Test => "TEST",
    };
    format!("[{}] {}{}", tag, if server.is_empty() { String::new() } else { format!("{}: ", server) }, rule)
}

pub const KINDS: &[&str] = &["slack", "teams", "discord", "telegram", "ntfy", "pagerduty", "webhook"];

#[derive(Clone, Debug)]
pub struct Channel {
    pub id: String,
    pub kind: String,
    pub name: String,
    pub enabled: bool,
    pub min_severity: Severity,
    pub url: String,
    pub token: String,
    pub chat: String,
    pub key: String,
    pub secret: String,
    pub headers: Vec<(String, String)>,
}

impl Channel {
    pub fn accepts(&self, s: Severity) -> bool {
        self.enabled && s >= self.min_severity
    }
}

/// "Name: value" lines (Dart `parseHeaderLines`).
pub fn parse_header_lines(raw: &str) -> Vec<(String, String)> {
    raw.lines()
        .filter_map(|l| {
            let (k, v) = l.split_once(':')?;
            let k = k.trim();
            if k.is_empty() {
                None
            } else {
                Some((k.to_string(), v.trim().to_string()))
            }
        })
        .collect()
}

fn s(v: &Value, k: &str) -> String {
    v.get(k).and_then(|x| x.as_str()).map(|x| x.trim().to_string()).unwrap_or_default()
}

/// Parse and validate one channel object. Errors are (field, message).
pub fn parse_channel(v: &Value) -> Result<Channel, (String, String)> {
    let e = |f: &str, m: &str| Err((f.to_string(), m.to_string()));
    if !v.is_object() {
        return e("", "must be an object");
    }
    let id = s(v, "id");
    if id.is_empty() || id.len() > 64 || !id.chars().all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-') {
        return e("id", "required: 1-64 chars of [A-Za-z0-9_-]");
    }
    let kind = s(v, "kind");
    if !KINDS.contains(&kind.as_str()) {
        return e("kind", "must be one of slack, teams, discord, telegram, ntfy, pagerduty, webhook");
    }
    let min_severity = match v.get("min_severity").and_then(|x| x.as_str()) {
        None => Severity::Warning,
        Some(x) => match Severity::parse(x) {
            Some(s) => s,
            None => return e("min_severity", "must be info, warning or critical"),
        },
    };
    let headers = match v.get("headers") {
        None | Some(Value::Null) => Vec::new(),
        Some(Value::String(raw)) => parse_header_lines(raw),
        Some(Value::Object(m)) => m.iter().map(|(k, v)| (k.clone(), v.as_str().map(String::from).unwrap_or_else(|| v.to_string()))).collect(),
        _ => return e("headers", "must be a string of \"Name: value\" lines or an object"),
    };
    let c = Channel {
        name: { let n = s(v, "name"); if n.is_empty() { kind.clone() } else { n } },
        id,
        enabled: v.get("enabled").and_then(|x| x.as_bool()).unwrap_or(true),
        min_severity,
        url: s(v, "url"),
        token: s(v, "token"),
        chat: s(v, "chat"),
        key: s(v, "key"),
        secret: v.get("secret").and_then(|x| x.as_str()).unwrap_or("").to_string(),
        headers,
        kind,
    };
    let https = |u: &str| u.starts_with("https://") || u.starts_with("http://");
    match c.kind.as_str() {
        "telegram" => {
            if c.token.is_empty() || !c.token.chars().all(|ch| ch.is_ascii_alphanumeric() || ch == ':' || ch == '_' || ch == '-') {
                return e("token", "bot token required");
            }
            if c.chat.is_empty() || c.chat.contains(char::is_whitespace) {
                return e("chat", "chat id required (-100… or @channel)");
            }
        }
        "pagerduty" => {
            if c.key.is_empty() {
                return e("key", "routing key required");
            }
        }
        _ => {
            if !https(&c.url) {
                return e("url", "an http(s) URL is required");
            }
        }
    }
    Ok(c)
}

pub struct ChannelRequest {
    pub url: String,
    pub headers: Vec<(String, String)>,
    pub body: String,
}

fn json_headers() -> Vec<(String, String)> {
    vec![("Content-Type".into(), "application/json".into())]
}

fn html_escape(s: &str) -> String {
    s.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;")
}

/// Printable ASCII only (Dart `headerSafe`).
pub fn header_safe(s: &str) -> String {
    s.chars().filter(|c| (' '..='~').contains(c)).collect::<String>().trim().to_string()
}

fn color(state: State, sev: Severity) -> u32 {
    match state {
        State::Resolved => 0x6FCF8A,
        State::Test => 0xFF6B2C,
        State::Firing => match sev {
            Severity::Critical => 0xF0506E,
            Severity::Warning => 0xF2C14E,
            Severity::Info => 0x6CB6FF,
        },
    }
}

/// Build the HTTP request for `c` (Dart `buildChannelRequest`, with signing).
pub fn build(c: &Channel, m: &Message) -> ChannelRequest {
    let cut = util::cut;
    let footer = format!("{} · {} · {}", m.server, m.severity.label(), m.at);
    match c.kind.as_str() {
        "slack" => ChannelRequest {
            url: c.url.clone(),
            headers: json_headers(),
            body: json!({
                "text": cut(&m.title, 300),
                "blocks": [
                    {"type": "header", "text": {"type": "plain_text", "text": cut(&m.title, 150)}},
                    {"type": "section", "text": {"type": "plain_text", "text": cut(&m.text, 2900)}},
                    {"type": "context", "elements": [{"type": "plain_text", "text": footer}]},
                ],
            })
            .to_string(),
        },
        "teams" => {
            let col = match m.state {
                State::Resolved => "Good",
                State::Test => "Accent",
                State::Firing => match m.severity {
                    Severity::Critical => "Attention",
                    Severity::Warning => "Warning",
                    Severity::Info => "Accent",
                },
            };
            ChannelRequest {
                url: c.url.clone(),
                headers: json_headers(),
                body: json!({
                    "type": "message",
                    "attachments": [{
                        "contentType": "application/vnd.microsoft.card.adaptive",
                        "contentUrl": null,
                        "content": {
                            "$schema": "http://adaptivecards.io/schemas/adaptive-card.json",
                            "type": "AdaptiveCard",
                            "version": "1.2",
                            "body": [
                                {"type": "TextBlock", "text": m.title, "weight": "Bolder", "size": "Medium", "color": col, "wrap": true},
                                {"type": "TextBlock", "text": cut(&m.text, 4000), "wrap": true},
                                {"type": "FactSet", "facts": [
                                    {"title": "Server", "value": m.server},
                                    {"title": "Severity", "value": m.severity.label()},
                                    {"title": "Value", "value": m.value},
                                    {"title": "Time", "value": m.at},
                                ]},
                            ],
                        },
                    }],
                })
                .to_string(),
            }
        }
        "discord" => ChannelRequest {
            url: c.url.clone(),
            headers: json_headers(),
            body: json!({
                "username": "Slash",
                "embeds": [{
                    "title": cut(&m.title, 256),
                    "description": cut(&m.text, 4000),
                    "color": color(m.state, m.severity),
                    "fields": [
                        {"name": "Server", "value": if m.server.is_empty() { "-" } else { &m.server }, "inline": true},
                        {"name": "Severity", "value": m.severity.label(), "inline": true},
                        {"name": "Value", "value": if m.value.is_empty() { "-" } else { &m.value }, "inline": true},
                    ],
                    "timestamp": m.at,
                }],
            })
            .to_string(),
        },
        "telegram" => ChannelRequest {
            url: format!("https://api.telegram.org/bot{}/sendMessage", c.token),
            headers: json_headers(),
            body: json!({
                "chat_id": c.chat,
                "parse_mode": "HTML",
                "disable_web_page_preview": true,
                "text": cut(&format!("<b>{}</b>\n{}\n<i>{}</i>", html_escape(&m.title), html_escape(&m.text), html_escape(&footer)), 4096),
            })
            .to_string(),
        },
        "ntfy" => {
            let prio = match m.state {
                State::Firing => match m.severity {
                    Severity::Critical => "5",
                    Severity::Warning => "4",
                    Severity::Info => "3",
                },
                _ => "3",
            };
            let tag = if m.state == State::Firing { m.severity.name() } else { m.state.name() };
            let mut headers = vec![
                ("Content-Type".to_string(), "text/plain; charset=utf-8".to_string()),
                ("Title".to_string(), header_safe(&m.title)),
                ("Priority".to_string(), prio.to_string()),
                ("Tags".to_string(), format!("slash,{}", tag)),
            ];
            if !c.token.is_empty() {
                headers.push(("Authorization".into(), format!("Bearer {}", c.token)));
            }
            ChannelRequest { url: c.url.clone(), headers, body: format!("{}\n{}", m.text, footer) }
        }
        "pagerduty" => {
            let resolve = m.state == State::Resolved;
            let mut b = json!({
                "routing_key": c.key,
                "event_action": if resolve { "resolve" } else { "trigger" },
                "dedup_key": m.dedup_key,
                "client": "Slash",
            });
            if !resolve {
                b["payload"] = json!({
                    "summary": cut(&m.title, 1024),
                    "source": if m.server.is_empty() { "slash" } else { &m.server },
                    "severity": m.severity.name(),
                    "timestamp": m.at,
                    "component": m.rule,
                    "custom_details": {"value": m.value, "detail": m.text},
                });
            }
            ChannelRequest { url: "https://events.pagerduty.com/v2/enqueue".into(), headers: json_headers(), body: b.to_string() }
        }
        _ => {
            // Generic webhook.
            let body = json!({
                "source": "slash",
                "event": format!("alert.{}", m.state.name()),
                "severity": m.severity.name(),
                "title": m.title,
                "text": m.text,
                "server": m.server,
                "rule": m.rule,
                "value": m.value,
                "dedup_key": m.dedup_key,
                "at": m.at,
            })
            .to_string();
            let mut headers: Vec<(String, String)> =
                c.headers.iter().filter(|(k, _)| !k.eq_ignore_ascii_case("content-type") && !k.eq_ignore_ascii_case("x-slash-event") && !k.eq_ignore_ascii_case("x-slash-signature")).cloned().collect();
            headers.push(("Content-Type".into(), "application/json".into()));
            headers.push(("X-Slash-Event".into(), format!("alert.{}", m.state.name())));
            if !c.secret.is_empty() {
                headers.push(("X-Slash-Signature".into(), http::sign_body(&c.secret, &body)));
            }
            ChannelRequest { url: c.url.clone(), headers, body }
        }
    }
}

#[derive(Debug, Clone)]
pub struct Delivery {
    pub channel_id: String,
    pub ok: bool,
    pub status: u16,
    pub error: Option<String>,
}

impl Delivery {
    pub fn to_json(&self) -> Value {
        json!({"channel_id": self.channel_id, "ok": self.ok, "status": self.status, "error": self.error})
    }
}

/// POST with up to 3 attempts; 429 / 5xx / network errors are retried with backoff.
pub fn send(c: &Channel, m: &Message) -> Delivery {
    let req = build(c, m);
    let mut last = Delivery { channel_id: c.id.clone(), ok: false, status: 0, error: None };
    for attempt in 0..3u64 {
        if attempt > 0 {
            std::thread::sleep(Duration::from_secs(attempt * 2));
        }
        match http::request(&http::Request::post(&req.url, req.headers.clone(), req.body.clone().into_bytes(), Duration::from_secs(15))) {
            Ok(r) if r.ok() => return Delivery { channel_id: c.id.clone(), ok: true, status: r.status, error: None },
            Ok(r) => {
                last.status = r.status;
                last.error = Some(format!("HTTP {}: {}", r.status, util::trunc_chars(r.text().trim(), 200)));
                if !(r.status == 429 || r.status >= 500) {
                    break;
                }
            }
            Err(e) => {
                last.error = Some(e.message.clone());
                if e.code == "unavailable" || e.code == "invalid_params" {
                    break;
                }
            }
        }
    }
    crate::log!("channel {} ({}): delivery failed: {:?}", c.id, c.kind, last.error);
    last
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ch(v: Value) -> Channel {
        parse_channel(&v).unwrap()
    }
    fn msg(state: State) -> Message {
        Message {
            state,
            severity: Severity::Critical,
            title: title_for(state, Severity::Critical, "web-1", "Disk / > 85%"),
            text: "Disk / at 91% <root> & \"quoted\"".into(),
            server: "web-1".into(),
            rule: "Disk / > 85%".into(),
            value: "91%".into(),
            at: "2026-12-10T10:00:00.000Z".into(),
            dedup_key: "srv1:r1".into(),
        }
    }
    fn body(r: &ChannelRequest) -> Value {
        serde_json::from_str(&r.body).unwrap()
    }
    fn hdr<'a>(r: &'a ChannelRequest, k: &str) -> Option<&'a str> {
        r.headers.iter().find(|(n, _)| n == k).map(|(_, v)| v.as_str())
    }

    // Mirrors test/alerts_test.dart → group('payloads').
    #[test]
    fn slack_block_kit() {
        let r = build(&ch(json!({"id":"c1","kind":"slack","url":"https://hooks.slack.com/services/T0/B0/xyz"})), &msg(State::Firing));
        assert!(r.url.starts_with("https://hooks.slack.com/"));
        let j = body(&r);
        assert_eq!(j["text"], "[CRITICAL] web-1: Disk / > 85%");
        let types: Vec<&str> = j["blocks"].as_array().unwrap().iter().map(|b| b["type"].as_str().unwrap()).collect();
        assert_eq!(types, ["header", "section", "context"]);
    }

    #[test]
    fn teams_workflows_adaptive_card() {
        let j = body(&build(&ch(json!({"id":"c2","kind":"teams","url":"https://prod-1.westus.logic.azure.com/workflows/abc"})), &msg(State::Firing)));
        assert_eq!(j["type"], "message");
        let att = &j["attachments"].as_array().unwrap()[0];
        assert_eq!(att["contentType"], "application/vnd.microsoft.card.adaptive");
        assert!(att.as_object().unwrap().contains_key("contentUrl"));
        assert!(att["contentUrl"].is_null());
        let card = &att["content"];
        assert_eq!(card["type"], "AdaptiveCard");
        assert_eq!(card["version"], "1.2");
        assert_eq!(card["$schema"], "http://adaptivecards.io/schemas/adaptive-card.json");
        assert!(card.get("actions").is_none());
        assert_eq!(card["body"][0]["color"], "Attention");
    }

    #[test]
    fn discord_colours() {
        let c = ch(json!({"id":"c3","kind":"discord","url":"https://discord.com/api/webhooks/1/abc"}));
        let e = &body(&build(&c, &msg(State::Firing)))["embeds"][0];
        assert_eq!(e["color"], 0xF0506E);
        assert_eq!(e["timestamp"], "2026-12-10T10:00:00.000Z");
        assert_eq!(body(&build(&c, &msg(State::Resolved)))["embeds"][0]["color"], 0x6FCF8A);
    }

    #[test]
    fn telegram_html_escaped() {
        let r = build(&ch(json!({"id":"c4","kind":"telegram","token":"123456:ABCDEFGHIJKLMNOPQRSTUVWXYZ","chat":"-100123"})), &msg(State::Firing));
        assert_eq!(r.url, "https://api.telegram.org/bot123456:ABCDEFGHIJKLMNOPQRSTUVWXYZ/sendMessage");
        let j = body(&r);
        assert_eq!(j["parse_mode"], "HTML");
        assert_eq!(j["chat_id"], "-100123");
        let t = j["text"].as_str().unwrap();
        assert!(t.contains("&lt;root&gt; &amp;"));
        assert!(t.starts_with("<b>[CRITICAL]"));
    }

    #[test]
    fn ntfy_headers() {
        let r = build(&ch(json!({"id":"c5","kind":"ntfy","url":"https://ntfy.sh/slash-alerts","token":"tk_abc"})), &msg(State::Firing));
        assert_eq!(hdr(&r, "Priority"), Some("5"));
        assert_eq!(hdr(&r, "Tags"), Some("slash,critical"));
        assert_eq!(hdr(&r, "Authorization"), Some("Bearer tk_abc"));
        assert_eq!(hdr(&r, "Title"), Some("[CRITICAL] web-1: Disk / > 85%"));
        assert!(r.body.starts_with("Disk / at 91%"));
        assert_eq!(header_safe("a·b\nc"), "abc");
    }

    #[test]
    fn pagerduty_trigger_and_resolve() {
        let c = ch(json!({"id":"c6","kind":"pagerduty","key":"abcdefghijklmnopqrstuvwxyz012345","min_severity":"critical"}));
        let t = body(&build(&c, &msg(State::Firing)));
        assert_eq!(t["event_action"], "trigger");
        assert_eq!(t["dedup_key"], "srv1:r1");
        assert_eq!(t["payload"]["severity"], "critical");
        assert_eq!(t["client"], "Slash");
        let r = body(&build(&c, &msg(State::Resolved)));
        assert_eq!(r["event_action"], "resolve");
        assert_eq!(r["dedup_key"], "srv1:r1");
        assert!(r.get("payload").is_none());
        assert!(!c.accepts(Severity::Warning));
        assert!(c.accepts(Severity::Critical));
    }

    #[test]
    fn webhook_signs_exact_body() {
        let c = ch(json!({"id":"c7","kind":"webhook","url":"https://example.com/hook","headers":"X-Team: ops\nAuthorization: Bearer t","secret":"s3cr'et"}));
        let r = build(&c, &msg(State::Firing));
        assert_eq!(hdr(&r, "X-Team"), Some("ops"));
        assert_eq!(hdr(&r, "Authorization"), Some("Bearer t"));
        assert_eq!(hdr(&r, "X-Slash-Event"), Some("alert.firing"));
        assert_eq!(hdr(&r, "X-Slash-Signature").unwrap(), http::sign_body("s3cr'et", &r.body));
        assert!(hdr(&r, "X-Slash-Signature").unwrap().starts_with("sha256="));
        assert_eq!(body(&r)["dedup_key"], "srv1:r1");
        // Object-form headers work too.
        let c = ch(json!({"id":"c8","kind":"webhook","url":"https://example.com/hook","headers":{"X-Team":"ops"}}));
        assert_eq!(hdr(&build(&c, &msg(State::Firing)), "X-Team"), Some("ops"));
        assert!(hdr(&build(&c, &msg(State::Firing)), "X-Slash-Signature").is_none());
    }

    #[test]
    fn validation() {
        assert!(parse_channel(&json!({"id":"x","kind":"pagerduty"})).is_err());
        assert!(parse_channel(&json!({"id":"x","kind":"slack","url":"ftp://x"})).is_err());
        assert!(parse_channel(&json!({"id":"bad id","kind":"slack","url":"https://x"})).is_err());
        assert!(parse_channel(&json!({"id":"x","kind":"telegram","token":"a b","chat":"1"})).is_err());
        assert!(parse_channel(&json!({"id":"x","kind":"sms"})).is_err());
        assert_eq!(title_for(State::Resolved, Severity::Warning, "", "CPU"), "[RESOLVED] CPU");
    }
}
