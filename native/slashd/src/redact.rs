//! Secret redaction for anything leaving the server towards an LLM provider
//! (and for MCP tool output). Conservative: false positives are fine.

use regex::Regex;
use std::sync::OnceLock;

pub const MARK: &str = "[REDACTED]";

fn rules() -> &'static Vec<(Regex, &'static str)> {
    static R: OnceLock<Vec<(Regex, &'static str)>> = OnceLock::new();
    R.get_or_init(|| {
        let r = |p: &str| Regex::new(p).expect("redaction regex");
        vec![
            // PEM private keys (also an unterminated block at the end of the text).
            (r(r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?(?:-----END [A-Z0-9 ]*PRIVATE KEY-----|\z)"), "[REDACTED PRIVATE KEY]"),
            // URLs with credentials: scheme://user:pass@host
            (r(r"(?i)\b([a-z][a-z0-9+.\-]*://)([^/\s:@]*):([^/\s@]+)@"), "${1}${2}:[REDACTED]@"),
            // JWTs.
            (r(r"\beyJ[A-Za-z0-9_\-]{5,}\.eyJ[A-Za-z0-9_\-]{5,}\.[A-Za-z0-9_\-]{5,}"), MARK),
            // Authorization schemes.
            (r(r"(?i)\b(bearer|basic|token|digest)\s+[A-Za-z0-9\-._~+/]{8,}=*"), "${1} [REDACTED]"),
            // Well-known token formats.
            (r(r"\b(?:AKIA|ASIA|AGPA|AIDA|AROA|ANPA|ANVA|AIPA)[A-Z0-9]{16}\b"), MARK),
            (r(r"\bsk-ant-[A-Za-z0-9_\-]{16,}"), MARK),
            (r(r"\bsk-(?:proj-)?[A-Za-z0-9_\-]{20,}"), MARK),
            (r(r"\b(?:sk|rk|pk)_(?:live|test)_[A-Za-z0-9]{10,}"), MARK),
            (r(r"\bgh[pousr]_[A-Za-z0-9]{30,}"), MARK),
            (r(r"\bgithub_pat_[A-Za-z0-9_]{30,}"), MARK),
            (r(r"\bglpat-[A-Za-z0-9_\-]{20,}"), MARK),
            (r(r"\bxox[abposr]-[A-Za-z0-9\-]{10,}"), MARK),
            (r(r"\bAIza[0-9A-Za-z_\-]{35}"), MARK),
            (r(r"(?i)(hooks\.slack\.com/services/)[A-Za-z0-9/]+"), "${1}[REDACTED]"),
            (r(r"(?i)(api\.telegram\.org/bot)[^/\s]+"), "${1}[REDACTED]"),
            // key = value / key: value / "key": "value" for secret-ish keys.
            (
                r(r#"(?i)([A-Za-z0-9_.\-]*(?:password|passwd|pwd|secret|token|api[_\-]?key|apikey|access[_\-]?key|private[_\-]?key|credential|auth[_\-]?key|session[_\-]?key|signature)[A-Za-z0-9_.\-]*"?\s*[:=]\s*)("[^"\n]*"|'[^'\n]*'|[^\s,;&"'}\]]+)"#),
                "${1}[REDACTED]",
            ),
        ]
    })
}

pub fn redact(s: &str) -> String {
    let mut out = std::borrow::Cow::Borrowed(s);
    for (re, rep) in rules() {
        if re.is_match(&out) {
            out = std::borrow::Cow::Owned(re.replace_all(&out, *rep).into_owned());
        }
    }
    out.into_owned()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn redacts_common_secrets() {
        let cases = [
            ("aws key AKIAIOSFODNN7EXAMPLE here", "AKIAIOSFODNN7EXAMPLE"),
            ("aws_secret_access_key = wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY", "wJalrXUtnFEMI"),
            ("Authorization: Bearer abcdef0123456789.xyz", "abcdef0123456789"),
            ("Authorization: Basic dXNlcjpwYXNzd29yZA==", "dXNlcjpwYXNzd29yZA"),
            ("DATABASE_URL=postgres://app:hunter2@db:5432/app", "hunter2"),
            ("redis://:s3cret@cache:6379", "s3cret"),
            ("password=hunter2 user=bob", "hunter2"),
            ("DB_PASSWORD: \"p@ss word\"", "p@ss word"),
            (r#"{"api_key": "abc123xyz", "ok": 1}"#, "abc123xyz"),
            ("secret='shh'", "shh"),
            ("GITHUB_TOKEN=ghp_0123456789abcdefghijklmnopqrstuvwxyz", "ghp_0123"),
            ("jwt eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U", "eyJzdWIi"),
            ("key sk-ant-api03-abcdefghijklmnopqrstuvwxyz", "sk-ant-api03"),
            ("https://hooks.slack.com/services/T000/B000/XXXXXXXX", "T000/B000"),
            ("-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjEAAAA\n-----END OPENSSH PRIVATE KEY-----", "b3BlbnNzaC1rZXkt"),
            ("-----BEGIN RSA PRIVATE KEY-----\nMIIEpAIBAAKCAQEA truncated", "MIIEpAIBAAK"),
        ];
        for (input, secret) in cases {
            let out = redact(input);
            assert!(!out.contains(secret), "{:?} -> {:?}", input, out);
            assert!(out.contains("REDACTED"), "{:?} -> {:?}", input, out);
        }
    }

    #[test]
    fn keeps_ordinary_text() {
        for s in ["nginx: upstream timed out (110: Connection timed out) while reading", "GET /api/users 200 12ms", "Disk / at 91%", "https://example.com/health"] {
            assert_eq!(redact(s), s);
        }
        // Key names survive so the model still sees what was there.
        assert_eq!(redact("password=hunter2"), "password=[REDACTED]");
        assert_eq!(redact("postgres://app:pw@db/x"), "postgres://app:[REDACTED]@db/x");
    }
}
