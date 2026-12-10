# slashd RPC protocol (v0.1)

The app runs `~/.slash/bin/slashd rpc` over an existing SSH session and talks
JSON Lines on stdin/stdout. slashd never opens a network port.

## Framing

* One JSON object per line, UTF-8, `\n` terminated. Max request line: 160 MiB.
* Request: `{"id": <int>, "method": "<name>", "params": {...}}` (`params` optional).
* Success: `{"id": <int>, "result": <json>}`
* Failure: `{"id": <int>, "error": {"code": "<snake_case>", "message": "<text>", ...extra}}`
* Requests run concurrently (max 64 in flight, else `busy`), so responses can
  arrive out of order — match them by `id`.
* Lines that aren't JSON get `{"id": null, "error": {"code": "parse_error", ...}}`.
* Nothing but protocol lines is ever written to stdout. Logs go to stderr, and
  only when `SLASHD_LOG=1`.
* **Streams.** A streaming method replies `{"id":n,"result":{"stream":n}}` at once,
  then sends `{"stream":n,"event":<json>}` lines, then `{"stream":n,"end":true}`.
  If a stream fails after it starts, the end line carries the error:
  `{"stream":n,"end":true,"error":{...}}`. The stream id is the request id.
* **Cancel.** `{"id":m,"method":"cancel","params":{"stream":n}}` returns
  `{"id":m,"result":{"cancelled":true|false}}`, then the stream's end line follows.
  `cancel` works on any in-flight request id, not only streams: a long `search`
  returns early with `"cancelled": true`, and `exec` kills its process group.
* **EOF.** When stdin closes, streams are cancelled at once. Plain requests get
  up to 30 s to finish. Then slashd exits with code 0.

### Conventions

* All timestamps (`ts`, `mtime`, `started_at`, `first_ts`, …) are **integer Unix
  seconds (UTC)**. `metrics.snapshot` also has `ts_ms`.
* Sizes are bytes. Percentages are floats rounded to 0.1.
* Paths: `~` and `~/x` expand to `$HOME`, relative paths are relative to `$HOME`,
  and paths are normalized lexically. Responses carry absolute paths.
* `mode` is an octal string such as `"0644"`.

### Error codes

| code | meaning |
|---|---|
| `invalid_params` | missing or invalid parameter |
| `unknown_method` | no such method |
| `parse_error` | the request line is not JSON |
| `not_found` | the file, container or version does not exist (or the object was pruned) |
| `permission_denied` | the SSH user can't do this. The app may retry in a separate `sudo -n ~/.slash/bin/slashd rpc` session |
| `conflict` | `fs.write` `expect_sha256` mismatch. Extra fields: `current_sha256`, `path` |
| `is_directory`, `not_a_directory`, `not_a_file`, `already_exists`, `read_only`, `no_space`, `io_error` | filesystem errors (`path` is included) |
| `invalid_pattern` | bad regex in `search` |
| `unavailable` | the needed tool or socket is missing (journalctl, docker, …) |
| `spawn_failed` | the command could not be started |
| `corrupt` | a store object failed decompression or verification |
| `busy` | too many concurrent requests |
| `too_large` | the request line exceeds the limit |
| `internal` | unexpected error |

---

## Methods

### `hello`
```json
{"id":1,"method":"hello"}
{"id":1,"result":{"version":"0.1.0","hostname":"web-1","os":"Ubuntu 22.04.4 LTS","kernel":"5.15.0-105-generic","kernel_name":"Linux","arch":"x86_64","uptime_s":864000,"cores":4,"user":"deploy","uid":1000,"home":"/home/deploy","is_root":false,"has_systemd":true,"has_docker":true,"in_container":false,"pid":4242,"slash_dir":"/home/deploy/.slash","daemon_running":true,"capabilities":["hello","ping","metrics.snapshot", "...", "cancel"]}}
```
`has_docker` is true only when this user can connect to the Engine API socket.

### `ping`
`{"id":2,"method":"ping"}` → `{"id":2,"result":{"pong":true,"ts":1709209815123}}`

### `metrics.snapshot`
CPU, network and disk-I/O rates need two samples. A background sampler runs
once per second while the session uses metrics, and stops after 90 s without a
metrics call. The first call blocks about 300 ms.
```json
{"id":3,"method":"metrics.snapshot"}
{"id":3,"result":{
  "ts":1709209815,"ts_ms":1709209815123,
  "cpu":{"total_pct":12.5,"per_core_pct":[10.0,15.1,9.9,14.8],"iowait_pct":0.4,"steal_pct":0.0},
  "cores":4,
  "load":[0.52,0.58,0.59],
  "mem":{"total":8340000000,"used":3100000000,"available":5240000000,"cached":2900000000,"free":400000000,"used_pct":37.2,"swap_total":2147479552,"swap_used":0},
  "disks":[{"mount":"/","fs":"ext4","dev":"/dev/vda1","total":81000000000,"used":31000000000,"avail":46000000000,"used_pct":40.3,"inodes_pct":12.1}],
  "net":[{"iface":"eth0","rx_bps":1520.0,"tx_bps":3011.0,"rx_total":123456789,"tx_total":987654321}],
  "diskio":[{"dev":"vda","read_bps":0.0,"write_bps":40960.0,"util_pct":0.8}],
  "procs":{"total":187,"running":1,"zombie":0},
  "top":[{"pid":812,"user":"www-data","cpu_pct":8.1,"mem_pct":2.3,"rss":190000000,"state":"S","cmd":"node /srv/app/server.js"}],
  "containers":[{"id":"3f2a9c1b7d4e","full_id":"3f2a…","name":"web","image":"nginx:1.25","state":"running","status":"Up 3 hours","created":1709100000,"started_at":1709198000,"restarts":0,"cpu_pct":0.3,"mem":10485760}],
  "services_failed":["certbot.service"],
  "uptime_s":864000}}
```
* `top`: the top 15 processes by CPU. `cpu_pct` is a percentage of one core, as in `top`.
* `containers`: these come from the Docker Engine API over `/var/run/docker.sock`
  (or `$DOCKER_HOST=unix://…`). The list is empty when the socket can't be reached.
  `cpu_pct` and `mem` come from cgroups and appear only for running containers.
  `restarts` and `started_at` come from inspect and can be `null`.
* `services_failed` comes from `systemctl --failed`. It is cached for 15 s, and empty without systemd.
* `net` leaves out `lo` and veth/CNI interfaces. `disks` leaves out pseudo and network filesystems.

### `metrics.stream` (stream)
`{"id":4,"method":"metrics.stream","params":{"interval_ms":2000}}` (min 500)
→ `{"id":4,"result":{"stream":4}}`, then `{"stream":4,"event":<snapshot as above>}` every interval.

### `metrics.history`
Reads the daemon's 1-minute history. The result is empty if the daemon never ran.
```json
{"id":5,"method":"metrics.history","params":{"minutes":1440,"max_points":300}}
{"id":5,"result":{"points":[{"ts":1709209800,"cpu":12.3,"mem_pct":37.2,"load1":0.52,"disk_pct":40.3,"rx_bps":1520.0,"tx_bps":3011.0}],"resolution_s":60,"daemon_running":true}}
```
`minutes` defaults to 60, max 10080 (7 days). `max_points` is optional; when
set, the points are averaged into buckets so at most that many come back.

### `fs.stat`
```json
{"id":6,"method":"fs.stat","params":{"path":"/etc/nginx/nginx.conf"}}
{"id":6,"result":{"exists":true,"path":"/etc/nginx/nginx.conf","kind":"file","size":1482,"mode":"0644","uid":0,"gid":0,"owner":"root","group":"root","mtime":1709100000,"sha256":"5891…"}}
```
* `kind` is `file`, `dir`, `symlink` or `other`. The path is not followed. A symlink adds `target` and `target_kind`.
* `sha256` is set only for regular files of 50 MiB or less, and is `null` otherwise.
  `readable:false` means the file exists but this user can't read it.
* A missing path gives `{"exists":false,"path":…}`. This is not an error.

### `fs.list`
```json
{"id":7,"method":"fs.list","params":{"path":"/etc/nginx","depth":2,"hidden":false}}
{"id":7,"result":{"path":"/etc/nginx","entries":[{"path":"/etc/nginx/conf.d","name":"conf.d","kind":"dir","size":4096,"mtime":1709100000,"mode":"0755","depth":1}],"truncated":false,"errors":0}}
```
* `depth` defaults to 1, max 4. The listing is breadth-first and sorted by name within each directory.
* At most 2000 entries come back (`truncated` is then true).
* `errors` counts subdirectories that couldn't be read.

### `fs.read`
```json
{"id":8,"method":"fs.read","params":{"path":"/etc/hosts","offset":0,"max_bytes":524288}}
{"id":8,"result":{"path":"/etc/hosts","content":"127.0.0.1 localhost\n","base64":null,"size":21,"offset":0,"length":21,"sha256":"…","mode":"0644","mtime":1709100000,"truncated":false}}
```
* `content` is the UTF-8 text, when the bytes are valid UTF-8 with no NUL. Otherwise `content` is null and `base64` holds the bytes.
* `max_bytes` defaults to 512 KiB, max 8 MiB.
* `sha256` is the hash of the **whole file**, for use as `expect_sha256`. It is null for files over 50 MiB that are read in part.

### `fs.write`
```json
{"id":9,"method":"fs.write","params":{"path":"/etc/nginx/nginx.conf","content":"…","expect_sha256":"5891…","mode":"0644","mkdirs":true,"reason":"raise worker_connections"}}
{"id":9,"result":{"path":"/etc/nginx/nginx.conf","prev_sha256":"5891…","sha256":"a1b2…","version_id":"18e0f3a1c2d0a3f9c","size":1490,"journaled":true}}
```
* Send exactly one of `content` (UTF-8 text) or `base64`.
* The write is atomic. slashd writes a temp file in the same directory, fsyncs it, and renames it into place.
  The existing mode and owner are kept (owner only when root or the same uid).
  Writing through a symlink replaces the link's target, not the link.
* `expect_sha256` is optional: `""` means "must not exist yet", and `null` or absent skips the check.
  On a mismatch you get error `conflict` with `current_sha256`.
* The old and new contents go into the version store. Files with secret-looking names
  (`.env*`, `*.key`, `*.pem`, `id_*`, `*secret*`, `*.p12`, `shadow`, `credentials*`, …)
  are journaled with hashes only (`stored:false`).

### `fs.delete`
`{"id":10,"method":"fs.delete","params":{"path":"/srv/app/old.conf","reason":"cleanup"}}`
→ `{"id":10,"result":{"path":"/srv/app/old.conf","prev_sha256":"…","version_id":"…"}}`
This deletes files and symlinks only. A directory gives `is_directory`.

### `fs.history`
```json
{"id":11,"method":"fs.history","params":{"path":"/etc/nginx","limit":50}}
{"id":11,"result":{"entries":[{"version_id":"18e0f3a1c2d0a3f9c","ts":1709209815,"path":"/etc/nginx/nginx.conf","prev_sha256":"5891…","sha256":"a1b2…","op":"write","reason":"raise worker_connections","size":1490,"stored":true,"user":"root"}]}}
```
* Entries are newest first. `path` is optional and matches the path itself or anything under it.
* `op` is `write`, `delete` or `tracked` (a change the daemon saw in a tracked file).
  A `tracked` entry with `sha256:null` means the file was deleted. Its `reason` is
  `"baseline"` the first time the file is seen, and `"deleted"` when it disappears.
* Optional `op` filter. `limit` defaults to 100, max 5000.

### `fs.restore`
```json
{"id":12,"method":"fs.restore","params":{"version_id":"18e0f3a1c2d0a3f9c"}}
{"id":12,"result":{"path":"/etc/nginx/nginx.conf","op":"write","prev_sha256":"a1b2…","sha256":"5891…","version_id":"18e0f3b0…"}}
```
* Undo: this writes the entry's **previous** content back, and journals the restore as a new
  `write` with reason `restore <id>`. If the file did not exist before that entry, the restore
  deletes it (`op:"delete"`). It is a `noop` if the file is already gone.
* Optional `which:"this"` re-applies the entry's own version instead.
* Optional `reason`.
* Error `not_found` means the object was pruned or never stored.

### `fs.object`
`{"id":13,"method":"fs.object","params":{"sha256":"5891…"}}`
→ `{"id":13,"result":{"sha256":"5891…","size":1482,"content":"…","base64":null}}`

### `search`
```json
{"id":14,"method":"search","params":{"root":"/srv/app","pattern":"DATABASE_URL","glob":"*.{js,ts,env}","ignore_case":false,"fixed":true,"max_results":500,"max_filesize":2097152,"hidden":false,"follow":false}}
{"id":14,"result":{"matches":[{"path":"/srv/app/src/db.ts","line":3,"col":22,"text":"const url = process.env.DATABASE_URL;"}],"files_scanned":5120,"truncated":false,"cancelled":false,"elapsed_ms":41}}
```
* The search is parallel. `pattern` uses Rust regex syntax, multi-line mode (`^`/`$` match per line), and is CRLF-aware.
  `fixed:true` treats the pattern as a literal.
* Each line gives at most one match. `col` is the 1-based byte column. `text` is at most 300 chars.
* slashd skips binary files (a NUL in the first 8 KiB), `.git`, `node_modules`, `.hg`, `.svn`,
  and `/proc`, `/sys`, `/dev`, `/run`. It applies the rules in the root `.gitignore`
  (globs, `/` anchoring, trailing `/`, `!` negation), and skips dotfiles unless `hidden`.
  Symlinks are skipped unless `follow` is set.
* `glob` matches the basename, or the path relative to the root if it contains `/`.
  It supports `*`, `**`, `?`, `[..]` and `{a,b}`.

### `exec`
```json
{"id":15,"method":"exec","params":{"cmd":"nginx -t","cwd":"/etc/nginx","timeout_ms":120000,"env":{"FOO":"1"},"stdin":"optional input"}}
{"id":15,"result":{"exit":0,"signal":null,"stdout":"","stderr":"nginx: configuration file /etc/nginx/nginx.conf test is successful\n","elapsed_ms":38,"timed_out":false,"cancelled":false,"truncated":false}}
```
* The command runs as `/bin/sh -c <cmd>` in its own process group. The default cwd is `$HOME`.
* On timeout or cancel, the group gets SIGTERM, then SIGKILL after 1.5 s.
* `stdout` and `stderr` are capped at 1 MiB each. slashd keeps the first and last 512 KiB,
  with a `… [N bytes omitted] …` marker in between, and sets `truncated`.
* `exit` is null if the command was killed before slashd saw it exit. A death by signal gives `exit = 128+signal` and `signal`.
* An `env` value of `null` unsets that variable.

### `exec.stream` (stream)
`{"id":16,"method":"exec.stream","params":{"cmd":"apt-get update","timeout_ms":0}}`
→ `{"id":16,"result":{"stream":16}}`
→ `{"stream":16,"event":{"fd":"out","data":"Hit:1 http://…\n"}}` … `{"stream":16,"event":{"fd":"err","data":"…"}}`
→ `{"stream":16,"event":{"exit":0,"signal":null,"elapsed_ms":5321,"timed_out":false}}`
→ `{"stream":16,"end":true}`

`timeout_ms` defaults to 0, which means no timeout. Cancel kills the process group.
UTF-8 sequences are never split across events.

### `logs.tail`
`source` is one of:
`{"kind":"file","path":"/var/log/nginx/error.log"}` ·
`{"kind":"journal","unit":"nginx.service"}` (`unit` optional) ·
`{"kind":"docker","container":"web"}` (a name or id)

```json
{"id":17,"method":"logs.tail","params":{"source":{"kind":"journal","unit":"nginx"},"lines":200}}
{"id":17,"result":{"lines":["2024-02-29T12:30:15+0000 web-1 nginx[812]: …"]}}
```
* Journal lines come from `journalctl -o short-iso`. Docker lines have an RFC 3339
  timestamp prefix (`timestamps=1`); slashd decodes the Engine API framing and falls
  back to `docker logs` if the socket can't be used.
* `.gz` files are decompressed. Each line is capped at 8 KiB.
* `follow:true` makes this a stream. Events are `{"lines":[…]}` batches: first the
  initial tail, then new lines as they arrive. File follow handles truncation and rotation.

### `logs.patterns`
```json
{"id":18,"method":"logs.patterns","params":{"source":{"kind":"docker","container":"api"},"lines":5000,"since_minutes":30,"limit":100}}
{"id":18,"result":{"templates":[
  {"template":"ERROR connection to <*> refused","count":340,"first_ts":1709209695,"last_ts":1709209815,"sample":"2024-02-29T12:30:15Z ERROR connection to 10.0.0.5:5432 refused","level":"error","pct":6.8},
  {"template":"GET <*> <*> <*>","count":4100,"first_ts":1709208015,"last_ts":1709209815,"sample":"…","level":"info","pct":82.0}],
 "total_lines":5000,"clusters":57}}
```
* Templates come from Drain: depth 4, similarity 0.5, at most 100 children per node.
* Before mining, slashd strips leading timestamps (ISO 8601 / RFC 3339, syslog, CLF `[dd/Mon/yyyy:…]`)
  and syslog `host ident[pid]:` prefixes. It masks numbers, hex, UUIDs, IPs (with port), URLs,
  paths and quoted strings as `<*>`.
* `level` is `error`, `warn`, `info` or `unknown`. It is guessed from the tokens and HTTP status codes,
  and journal `PRIORITY` is used when present.
* Sort order: `error` templates first, then by `count` descending.
* `since_minutes` filters by the parsed timestamp. Lines without a timestamp, such as stack
  traces, take the previous line's timestamp.

### `timeline`
```json
{"id":19,"method":"timeline","params":{"since_minutes":1440,"kinds":["deploy","config_change","oom"],"limit":2000}}
{"id":19,"result":{"events":[
  {"ts":1709200000,"kind":"package","title":"apt: upgrade 2 (nginx openssl)","detail":"apt-get upgrade -y\nUpgrade: …","source":"apt"},
  {"ts":1709209000,"kind":"deploy","title":"api → 2222abcd","detail":"pull: Fast-forward\n/srv/api","source":"/srv/api"},
  {"ts":1709209700,"kind":"oom","title":"OOM killer killed java (pid 4242)","detail":"Out of memory: Killed process 4242 (java) …","source":"kernel"}],
 "since":1709123415,"truncated":false}}
```
* `events` are sorted oldest to newest. When there are more than `limit` (default 2000), the most recent are kept.
* `kinds` is an optional filter.

| kind | source |
|---|---|
| `config_change` | store journal, `op:"tracked"` (not baseline). `detail` is JSON with `version_id`, `prev_sha256`, `sha256` |
| `slash` | store journal, writes and deletes made through slashd (`source` = `slashd:<version_id>`) |
| `package` | `/var/log/apt/history.log*` (else `dpkg.log*`), `dnf.rpm.log*`, `yum.log*`. Rotated `.gz` files included |
| `service` | `journalctl _PID=1`: unit started, stopped, reloaded, failed, or restarting. Session and timer noise is filtered |
| `container` | Docker `/events` (create, start, restart, stop, die with exit code, destroy, unhealthy) plus container start times |
| `oom` | kernel log (`journalctl -k`, or `dmesg` without journald) and Docker `oom` events |
| `reboot` | `/proc/stat` btime and `journalctl --list-boots` |
| `deploy` | HEAD reflog of tracked git repos, plus HEAD changes the daemon recorded |
| `login` | accepted SSH logins (journal auth facility or `/var/log/auth.log` / `secure`) |

Every source is best-effort. A source that is missing or unreadable adds nothing.

### `track.get` / `track.set` / `track.suggest` / `track.scan`
```json
{"id":20,"method":"track.suggest"}
{"id":20,"result":{"paths":["/etc/nginx","/srv/api/docker-compose.yml","/srv/api"],"items":[{"path":"/etc/nginx","kind":"config"},{"path":"/srv/api/docker-compose.yml","kind":"compose"},{"path":"/srv/api","kind":"repo"}]}}
{"id":21,"method":"track.set","params":{"paths":["/etc/nginx","/srv/api"]}}
{"id":21,"result":{"paths":["/etc/nginx","/srv/api"],"rejected":[]}}
{"id":22,"method":"track.get"}
{"id":22,"result":{"paths":["/etc/nginx","/srv/api"],"files_tracked":12,"repos_tracked":1}}
{"id":23,"method":"track.scan"}
{"id":23,"result":{"files":12,"changed":1,"deploys":0,"roots":2}}
```
* A tracked file or directory has its text files (1 MiB or less, not binary, not secret-named)
  versioned into the store when their sha changes. The first sighting is journaled as
  `tracked`/`baseline`. Directories are walked up to depth 6 and 5000 files, skipping
  `.git`, `node_modules`, `vendor`, `*.log` and similar.
* A tracked directory that contains `.git` is treated as an app repo. Its HEAD changes become `deploy` events.
* The daemon scans every 60 s. `track.scan` runs a scan now (useful when no daemon runs).
* Suggestions: well-known config directories under `/etc`, compose files and git repos under
  `/srv`, `/opt`, `/var/www` and `~` (depth 3). Secrets are never suggested or stored.

### `daemon.status`
```json
{"id":24,"method":"daemon.status"}
{"id":24,"result":{"installed":true,"mode":"systemd-system","running":true,"pid":901,"version":"0.1.0","rpc_version":"0.1.0","started_at":1709100000,"last_sample_ts":1709209810,"stale":false,"history_points":1440,"tracked_count":2,"store_bytes":181234,"store_objects":40,"store_cap":209715200}}
```
`mode` is one of `systemd-system`, `systemd-user`, `cron`, `nohup` or `null`.
`version` is the running daemon's version, from its heartbeat. Compare it with
`rpc_version` to know when to re-run `install-service` after an upgrade.

---

## CLI subcommands

| command | purpose |
|---|---|
| `slashd rpc` | the stdio server described above |
| `slashd daemon` | background mode: samples every 10 s, writes 1-minute history (7 days), scans tracked paths every 60 s, prunes the store hourly. Single instance (flock on `~/.slash/daemon.lock`) |
| `slashd install-service` | installs and (re)starts the daemon. Root + systemd: `/etc/systemd/system/slashd.service`. Non-root + systemd: `systemctl --user` with `loginctl enable-linger`. Otherwise a crontab `@reboot` entry plus an immediate detached start. Prints one JSON line: `{"ok":true,"mode":"…","running":true,"pid":123,"notes":[…]}` |
| `slashd uninstall-service` | stops and removes all of the above. Prints `{"ok":true,"running":false}` |
| `slashd status` | prints the `daemon.status` JSON |
| `slashd version` | prints the version |

## On-disk layout (`~/.slash`, or `$SLASHD_HOME`)

```
bin/slashd                      the binary (uploaded by the app)
store/objects/<aa>/<sha256>     zlib-compressed content (dirs 0700, files 0600)
store/journal.jsonl             append-only journal (flock + fsync)
history/metrics-YYYYMMDD.bin    28-byte LE records: u32 ts, f32 cpu, mem_pct, load1, disk_pct, rx_bps, tx_bps
track.json                      tracked paths
track-state.json                last seen sha/size/mtime per tracked file, HEAD per repo
deploys.jsonl                   HEAD changes the daemon recorded
daemon.pid, daemon.json         daemon pid and heartbeat
service.json                    how the service was installed
config.json                     optional: {"store_cap_mb": 200}
```
The store is pruned oldest-first down to the cap (default 200 MiB, or
`$SLASHD_STORE_CAP_MB`). Pruning never removes the newest version of a path or
the version before it, so the latest change can always be undone.
