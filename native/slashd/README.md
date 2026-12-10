# slashd

`slashd` is a small, dependency-light Rust agent. The Slash app installs it on a
user's Linux servers over SSH and talks to it through the existing SSH
connection: `~/.slash/bin/slashd rpc` speaks JSON Lines on stdin/stdout.
slashd **never opens a network port**.

It covers metrics (live and 7-day history), file operations with an undo
journal and content-addressed version store, ripgrep-style search, command
execution, logs (tail, follow and Drain template mining), an incident
timeline, and "time machine" tracking of config files and app repos.

Since 0.2 it also includes:

* **Sentinel** (inside `slashd daemon`): it watches the server using rules from `~/.slash/sentinel.json`.
  Rules cover CPU, memory, disk, inodes, swap and load thresholds with `for_minutes` and hysteresis,
  failed units, container deaths, OOMs, unhealthy containers and restart loops, OOM kills,
  HTTP/TCP/TLS-cert checks, missing processes, SSH logins from new IPs, tracked config changes and
  log patterns. It opens deduplicated incidents in `~/.slash/incidents/`, has the user's LLM
  (Anthropic or OpenAI-compatible, their key) investigate each one with read-only tools,
  and notifies Slack, Teams, Discord, Telegram, ntfy, PagerDuty or signed webhooks with the diagnosis.
  It never changes the system. Outgoing HTTP uses `curl` (or `wget`); there is still no TLS crate and no listener.
* **MCP server** (`slashd mcp`): lets Claude Code, Codex or Gemini CLI inspect the server
  through 9 read-only tools. With `--allow-writes` / `--allow-exec` it adds versioned writes and exec.

See [PROTOCOL.md](PROTOCOL.md) for the wire protocol.

## Build

Requirements: Rust 1.80+ with the `x86_64-unknown-linux-musl` and
`aarch64-unknown-linux-musl` targets. No C toolchain is needed: the musl
targets link with `rust-lld`.

```sh
rustup target add x86_64-unknown-linux-musl aarch64-unknown-linux-musl
./build.sh
```

`build.sh` builds static, stripped release binaries for both targets
(`opt-level="z"` overall, `opt-level=3` for the regex, hashing and compression
crates, LTO, `codegen-units=1`, `panic=abort`). It writes:

```
assets/slashd/slashd-x86_64.gz
assets/slashd/slashd-aarch64.gz
assets/slashd/VERSION
```

Development:

```sh
cargo test                 # unit tests (parsers, Drain, store, search, fs ops, …)
cargo build && printf '%s\n' '{"id":1,"method":"hello"}' | ./target/debug/slashd rpc
SLASHD_LOG=1 …             # debug logging to stderr
SLASHD_HOME=/tmp/x …       # use another state dir instead of ~/.slash
SLASHD_HOME=/tmp/x ./target/debug/slashd sentinel-check   # dry-run the sentinel config
./target/debug/slashd mcp --print-config claude           # MCP client setup
printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"tools/list"}' | ./target/debug/slashd mcp
```

Linux-only behaviour (/proc, cgroups, journald, systemd) degrades gracefully on
other systems, so the RPC server also runs on macOS for local testing.

## How the app installs it

1. `uname -m` → choose `slashd-x86_64.gz` (`x86_64`/`amd64`) or `slashd-aarch64.gz` (`aarch64`/`arm64`).
2. `mkdir -p ~/.slash/bin`
3. Upload the gzip to `~/.slash/bin/slashd.gz` (SFTP, or `cat > …` over the exec channel).
4. `gunzip -f ~/.slash/bin/slashd.gz && chmod +x ~/.slash/bin/slashd`
5. `~/.slash/bin/slashd version`: it must print the contents of `assets/slashd/VERSION`.
6. Optional, with the user's consent: `~/.slash/bin/slashd install-service`. This starts the
   background daemon (history, tracking) and prints a JSON status line.
7. Sessions: open an exec channel running `~/.slash/bin/slashd rpc`.
   If a call returns `permission_denied` and the user allows it, open a second channel
   with `sudo -n ~/.slash/bin/slashd rpc`.
8. Sentinel: write `~/.slash/sentinel.json` and (if AI is on) `~/.slash/ai.key` with `fs.write`
   `"mode":"600"`, check them with `sentinel.validate` / `sentinel.test`, and make sure the daemon
   runs (`install-service`). No restart is needed: the daemon reloads the config when it changes.

To upgrade, repeat steps 3–5. If `daemon.status` reports a different `version`
from the new binary, run `install-service` again; it restarts the daemon.

## Design notes

* **No async runtime.** slashd uses std threads and channels: one reader, one stdout
  writer thread (so lines are atomic), and a worker thread per request (at most 64).
* **Footprint.** The binary is a static musl build of about 2.1–2.7 MB (about 1.1–1.2 MB gzipped).
  A typical session uses about 7 MB RSS. Search temporarily uses more: up to 8 threads,
  each with a read buffer.
* **Safety.** Everything runs as the SSH user. There is no privilege escalation and no
  network listener. Store objects are addressed only by validated sha256 hex. Files with
  secret-looking names are never copied into the store, and file contents are never logged.
  Writes are atomic (temp file, fsync, rename) and keep the existing mode and owner.
* **Outgoing HTTP without a TLS crate.** Channels, heartbeats and LLM calls shell out to `curl`
  (`-q -K <0600 config file>`, body on stdin) or GNU `wget` (`--config`, `-i <url file>`,
  `--post-file`). Keys, tokens, webhook URLs and bodies never appear on argv. If neither tool
  exists, the call fails with `unavailable`.
* **AI safety.** Context is redacted before it leaves the machine. The model's `run` tool executes
  allowlisted argv pipelines directly (no shell), with a timeout, a process-group kill and capped output.
  `read_file` refuses secrets. Investigations are capped at 2 concurrent and 12 per hour.
* **Robustness.** slashd works without systemd, without docker, inside containers, as
  non-root, and with read-only directories. A failing source (journal, docker, apt logs, …)
  contributes nothing instead of failing the call.

Dependencies: `serde`, `serde_json`, `regex`, `memchr`, `sha2` (also used for the hand-rolled
HMAC-SHA256), `flate2` (pure-Rust miniz backend) and `libc`. 0.2 added no crates.
