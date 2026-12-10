# slashd

`slashd` is a small, dependency-light Rust agent. The Slash app installs it on a
user's Linux servers over SSH and talks to it through the existing SSH
connection: `~/.slash/bin/slashd rpc` speaks JSON Lines on stdin/stdout.
slashd **never opens a network port**.

It covers metrics (live and 7-day history), file operations with an undo
journal and content-addressed version store, ripgrep-style search, command
execution, logs (tail, follow and Drain template mining), an incident
timeline, and "time machine" tracking of config files and app repos.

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

To upgrade, repeat steps 3–5. If `daemon.status` reports a different `version`
from the new binary, run `install-service` again; it restarts the daemon.

## Design notes

* **No async runtime.** slashd uses std threads and channels: one reader, one stdout
  writer thread (so lines are atomic), and a worker thread per request (at most 64).
* **Footprint.** The binary is a static musl build of about 1.7–2.2 MB (about 0.9–1.0 MB gzipped).
  A typical session uses about 7 MB RSS. Search temporarily uses more: up to 8 threads,
  each with a read buffer.
* **Safety.** Everything runs as the SSH user. There is no privilege escalation and no
  network listener. Store objects are addressed only by validated sha256 hex. Files with
  secret-looking names are never copied into the store, and file contents are never logged.
  Writes are atomic (temp file, fsync, rename) and keep the existing mode and owner.
* **Robustness.** slashd works without systemd, without docker, inside containers, as
  non-root, and with read-only directories. A failing source (journal, docker, apt logs, …)
  contributes nothing instead of failing the call.

Dependencies: `serde`, `serde_json`, `regex`, `memchr`, `sha2`, `flate2`
(pure-Rust miniz backend) and `libc`.
