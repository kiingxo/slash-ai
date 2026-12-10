/// Server-side checks as POSIX `sh`: one shared measurement library used by
/// the phone's SSH probe and by the self-contained watchdog that runs every
/// minute on the server (systemd user timer or cron) and posts to webhooks.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

import '../parsers.dart' show parseSections, sectionMarker, shellQuote;
import 'alert_models.dart';
import 'channel_payloads.dart';

/// Bumped when the generated script's behaviour changes.
const watchdogVersion = 1;

/// Install location on the server, relative to `$HOME`.
const watchdogDir = r'$HOME/.slash/watchdog';

final _safeId = RegExp(r'^[A-Za-z0-9_-]+$');

String _id(String id) {
  if (!_safeId.hasMatch(id)) throw ArgumentError('Unsafe rule id: $id');
  return id;
}

/// Measurement functions shared by the probe and the watchdog. `probe KIND
/// ARGS…` sets ST (ok|bad|nodata, empty for threshold kinds), VAL and DET.
const shellLib = r'''
PROC=${SLASH_WD_PROC:-/proc}
have() { command -v "$1" >/dev/null 2>&1; }
cpu_sample() { awk '/^cpu /{print $2+$3+$4+$5+$6+$7+$8+$9" "$5+$6; exit}' "$PROC/stat" 2>/dev/null; }
m_cpu() {
  a=$(cpu_sample); [ -n "$a" ] || return 0
  sleep "${SLASH_WD_CPU_WAIT:-1}"
  b=$(cpu_sample)
  awk -v a="$a" -v b="$b" 'BEGIN{split(a,x," ");split(b,y," ");t=y[1]-x[1];i=y[2]-x[2];if(t>0)printf "%.1f",(t-i)/t*100}'
}
m_mem() {
  awk '/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2;h=1} /^MemFree:/{f=$2} END{if(!h)a=f; if(t>0)printf "%.1f",(t-a)/t*100}' "$PROC/meminfo" 2>/dev/null
}
probe() {
  ST=; VAL=; DET=
  kind=$1; shift
  case $kind in
    cpu) VAL=$(m_cpu); DET="CPU at ${VAL:-?}%";;
    memory) VAL=$(m_mem); DET="Memory at ${VAL:-?}%";;
    disk)
      VAL=$(df -P -- "$1" 2>/dev/null | awk 'NR==2{sub("%","",$5);print $5}')
      DET="Disk $1 at ${VAL:-?}%";;
    load) VAL=$(awk '{print $1}' "$PROC/loadavg" 2>/dev/null); DET="Load average ${VAL:-?}";;
    service)
      if ! have systemctl; then ST=nodata; DET='systemctl not available'; return 0; fi
      s=$(systemctl is-active -- "$1" 2>/dev/null); [ -n "$s" ] || s=unknown
      if [ "$s" = active ]; then ST=ok; VAL=1; else ST=bad; VAL=0; fi
      DET="Service $1 is $s";;
    container)
      if ! have docker; then ST=nodata; DET='docker not available'; return 0; fi
      cname=$1; prev=${2:-}
      out=$(docker inspect -f '{{.State.Status}} {{.State.Restarting}} {{.RestartCount}}' "$cname" 2>&1)
      if [ $? -ne 0 ]; then
        case $out in
          *[Nn]o\ such*) ST=bad; VAL=0; DET="Container $cname not found";;
          *) ST=nodata; DET="docker: $(printf '%s' "$out" | head -n 1)";;
        esac
        return 0
      fi
      set -- $out
      VAL=${3:-0}
      if [ "$1" != running ] || [ "$2" = true ]; then ST=bad; DET="Container $cname is $1"
      elif [ -n "$prev" ] && [ "$VAL" -gt "$prev" ] 2>/dev/null; then ST=bad; DET="Container $cname restarted (restarts: $VAL)"
      else ST=ok; DET="Container $cname running"; fi;;
    http)
      url=$1; exp=${2:-0}; want=$3; maxms=${4:-0}; to=${5:-10}
      tmp="${TMPDIR:-/tmp}/slash-wd-$$.body"
      if have curl; then
        out=$(curl -sS -L -o "$tmp" -w '%{http_code} %{time_total}' --max-time "$to" "$url" 2>/dev/null)
        code=${out%% *}; ms=$(awk -v s="${out#* }" 'BEGIN{printf "%d",s*1000}')
      elif have wget; then
        t0=$(date +%s); hdr=$(wget -q -S -O "$tmp" -T "$to" "$url" 2>&1); t1=$(date +%s)
        code=$(printf '%s\n' "$hdr" | awk '$1 ~ /^HTTP\//{c=$2} END{print c+0}'); ms=$(( (t1 - t0) * 1000 ))
      else
        ST=nodata; DET='curl or wget required'; return 0
      fi
      VAL=$ms
      if [ "${code:-0}" -eq 0 ] 2>/dev/null; then ST=bad; DET="$url unreachable"
      elif [ "$exp" -gt 0 ] && [ "$code" -ne "$exp" ]; then ST=bad; DET="$url returned $code (expected $exp)"
      elif [ "$exp" -eq 0 ] && { [ "$code" -lt 200 ] || [ "$code" -ge 400 ]; }; then ST=bad; DET="$url returned $code"
      elif [ -n "$want" ] && ! grep -F -q -- "$want" "$tmp" 2>/dev/null; then ST=bad; DET="$url body is missing \"$want\""
      elif [ "$maxms" -gt 0 ] && [ "$ms" -gt "$maxms" ]; then ST=bad; DET="$url slow: ${ms}ms (limit ${maxms}ms)"
      else ST=ok; DET="$url $code in ${ms}ms"; fi
      rm -f "$tmp";;
    tls)
      host=$1; port=${2:-443}; days=${3:-14}
      if ! have openssl; then ST=nodata; DET='openssl not available'; return 0; fi
      tc=; have timeout && tc='timeout 15'
      pem=$(echo | $tc openssl s_client -servername "$host" -connect "$host:$port" 2>/dev/null | sed -n '/-BEGIN CERTIFICATE-/,/-END CERTIFICATE-/p')
      if [ -z "$pem" ]; then ST=bad; DET="No certificate from $host:$port"; return 0; fi
      end=$(printf '%s\n' "$pem" | openssl x509 -noout -enddate 2>/dev/null | cut -d= -f2)
      es=$(date -u -d "$end" +%s 2>/dev/null)
      if [ -n "$es" ]; then
        VAL=$(( (es - $(date +%s)) / 86400 )); DET="TLS $host expires in ${VAL}d ($end)"
      else
        if printf '%s\n' "$pem" | openssl x509 -noout -checkend $((days * 86400)) >/dev/null 2>&1; then ST=ok; else ST=bad; fi
        DET="TLS $host expires $end"
      fi;;
    tcp)
      host=$1; port=$2
      if have nc; then nc -z -w 5 "$host" "$port" >/dev/null 2>&1; trc=$?
      elif have bash; then
        if have timeout; then timeout 6 bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$host" "$port" 2>/dev/null; trc=$?
        else bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$host" "$port" 2>/dev/null; trc=$?; fi
      else ST=nodata; DET='nc or bash required'; return 0; fi
      if [ "$trc" -eq 0 ]; then ST=ok; VAL=1; DET="TCP $host:$port open"; else ST=bad; VAL=0; DET="TCP $host:$port unreachable"; fi;;
    *) ST=nodata; DET="unknown check $kind";;
  esac
  return 0
}
''';

/// Probe arguments for [rule] (after the kind).
List<String> probeArgs(AlertRule rule, {int? previousRestarts}) {
  ({String host, String port}) hostPort(String def) {
    final t = rule.target.trim();
    final i = t.lastIndexOf(':');
    return i > 0 ? (host: t.substring(0, i), port: t.substring(i + 1)) : (host: t, port: def);
  }

  return switch (rule.kind) {
    AlertKind.disk => [rule.target.trim().isEmpty ? '/' : rule.target.trim()],
    AlertKind.service || AlertKind.container when rule.target.trim().isEmpty => throw ArgumentError('Missing name'),
    AlertKind.service => [rule.target.trim()],
    AlertKind.container => [rule.target.trim(), if (previousRestarts != null) '$previousRestarts'],
    AlertKind.http => [
      rule.target.trim(),
      '${rule.expectStatus}',
      rule.bodyContains,
      '${rule.maxLatencyMs}',
      '${rule.timeoutSeconds.clamp(1, 60)}',
    ],
    AlertKind.tls => () {
      final hp = hostPort('443');
      return [hp.host, hp.port, rule.threshold.round().toString()];
    }(),
    AlertKind.tcp => () {
      final hp = hostPort('22');
      return [hp.host, hp.port];
    }(),
    _ => const <String>[],
  };
}

/// Rules evaluated over SSH on [serverId] (by the phone probe and watchdog).
List<AlertRule> serverSideRules(List<AlertRule> rules, String serverId) => [
  for (final r in rules)
    if (r.enabled && r.kind != AlertKind.unreachable && r.appliesTo(serverId)) r,
];

// ---------------------------------------------------------------------------
// Phone probe
// ---------------------------------------------------------------------------

/// One SSH round trip measuring every rule for a server, plus the watchdog's
/// last-run stamp (to flag a stale watchdog).
String buildProbeScript(List<AlertRule> rules, {Map<String, int> previousRestarts = const {}}) {
  final b = StringBuffer('set +e\n$shellLib\n');
  for (final r in rules) {
    final List<String> args;
    try {
      args = probeArgs(r, previousRestarts: previousRestarts[r.id]);
    } on ArgumentError {
      continue;
    }
    b
      ..writeln("printf '\\n$sectionMarker%s\\n' ${shellQuote('R:${_id(r.id)}')}")
      ..writeln('probe ${r.kind.name} ${args.map(shellQuote).join(' ')}')
      ..writeln(r'''printf '%s|%s|%s\n' "$ST" "$VAL" "$(printf '%s' "$DET" | tr '\n' ' ')"''');
  }
  b
    ..writeln("printf '\\n${sectionMarker}WATCHDOG\\n'")
    ..writeln('cat "$watchdogDir/last-run" 2>/dev/null || echo 0')
    ..writeln('date +%s');
  return b.toString();
}

@immutable
class ProbeResult {
  const ProbeResult({required this.samples, this.watchdogLastRun, this.serverNow});

  final Map<String, CheckSample> samples;
  final DateTime? watchdogLastRun;
  final DateTime? serverNow;

  /// How long since the watchdog last ran, by the server's own clock.
  Duration? get watchdogAge =>
      watchdogLastRun == null || serverNow == null ? null : serverNow!.difference(watchdogLastRun!);
}

ProbeResult parseProbeOutput(String output) {
  final sections = parseSections(output);
  final samples = <String, CheckSample>{};
  for (final e in sections.entries) {
    if (!e.key.startsWith('R:')) continue;
    final line = e.value.split('\n').lastWhere((l) => l.contains('|'), orElse: () => '');
    if (line.isEmpty) {
      samples[e.key.substring(2)] = const CheckSample.noData('no output');
      continue;
    }
    final first = line.indexOf('|');
    final second = line.indexOf('|', first + 1);
    final st = line.substring(0, first);
    final val = line.substring(first + 1, second < 0 ? line.length : second);
    final det = second < 0 ? '' : line.substring(second + 1);
    samples[e.key.substring(2)] = CheckSample(
      status: switch (st) {
        'ok' => SampleStatus.ok,
        'bad' => SampleStatus.bad,
        'nodata' => SampleStatus.noData,
        _ => null,
      },
      value: double.tryParse(val),
      detail: det,
    );
  }
  final wd = (sections['WATCHDOG'] ?? '').split('\n').map((l) => int.tryParse(l.trim())).whereType<int>().toList();
  DateTime? at(int? s) => s == null || s <= 0 ? null : DateTime.fromMillisecondsSinceEpoch(s * 1000);
  return ProbeResult(
    samples: samples,
    watchdogLastRun: wd.isNotEmpty ? at(wd.first) : null,
    serverNow: wd.length > 1 ? at(wd[1]) : null,
  );
}

// ---------------------------------------------------------------------------
// Watchdog
// ---------------------------------------------------------------------------

/// Inputs for one server's watchdog.
@immutable
class WatchdogSpec {
  const WatchdogSpec({
    required this.serverId,
    required this.serverName,
    required this.rules,
    required this.channels,
    this.heartbeatUrl = '',
  });

  final String serverId;
  final String serverName;

  /// All rules; filtered with [serverSideRules].
  final List<AlertRule> rules;

  /// With secrets attached; disabled / unconfigured ones are skipped.
  final List<AlertChannel> channels;
  final String heartbeatUrl;

  List<AlertRule> get effectiveRules => serverSideRules(rules, serverId);
  List<AlertChannel> get effectiveChannels => [
    for (final c in channels)
      if (c.enabled && c.configured) c,
  ];

  /// Changes whenever the installed watchdog would differ (mutes excluded:
  /// they are pushed as files).
  String get fingerprint {
    final data = jsonEncode({
      'v': watchdogVersion,
      'server': serverName,
      'rules': [for (final r in effectiveRules) r.copyWith(clearMute: true).toJson()],
      'channels': [
        for (final c in effectiveChannels) {...c.toJson(), 'fields': c.fields},
      ],
      'heartbeat': heartbeatUrl,
    });
    return sha256.convert(utf8.encode(data)).toString().substring(0, 12);
  }
}

String _seconds(int minutes) => '${minutes.clamp(0, 100000) * 60}';

String _numLit(double v) => v == v.roundToDouble() ? '${v.toInt()}' : v.toStringAsFixed(2);

/// The executable watchdog (no secrets; those live in `watchdog.conf`).
String buildWatchdogScript(WatchdogSpec spec, {DateTime? generatedAt}) {
  final rules = spec.effectiveRules;
  final b = StringBuffer()
    ..writeln('#!/bin/sh')
    ..writeln('# Slash watchdog v$watchdogVersion for ${spec.serverName.replaceAll('\n', ' ')}')
    ..writeln(
      '# Generated ${(generatedAt ?? DateTime.now()).toUtc().toIso8601String()} by Slash. Reinstall from the app to change it.',
    )
    ..writeln('# Usage: watchdog.sh [--status | --test | --version]')
    ..writeln('WD_VERSION=$watchdogVersion')
    ..writeln('WD_SERVER=${shellQuote(spec.serverName)}')
    ..writeln('WD_SERVER_ID=${shellQuote(spec.serverId)}')
    ..writeln('WD_FINGERPRINT=${spec.fingerprint}')
    ..write(_watchdogPrelude)
    ..writeln(shellLib)
    ..write(_watchdogEngine)
    ..writeln('rules() {');
  if (rules.isEmpty) b.writeln('  :');
  for (final r in rules) {
    final List<String> args;
    try {
      args = probeArgs(r);
    } on ArgumentError {
      continue;
    }
    b
      ..writeln(
        '  R_ID=${_id(r.id)} R_KIND=${r.kind.name} R_SEV=${r.severity.name} R_SEVI=${r.severity.index} '
        'R_FOR=${_seconds(r.forMinutes)} R_NEED=${r.consecutive.clamp(1, 1000)} R_REC=${r.recoverAfter.clamp(1, 1000)} '
        'R_COOL=${_seconds(r.cooldownMinutes)} R_EVERY=${_seconds(r.renotifyMinutes)} R_RES=${r.notifyResolved ? 1 : 0} '
        'R_THR=${_numLit(r.threshold)} R_HYST=${_numLit(r.effectiveHysteresis)} R_UNIT=${shellQuote(r.kind.unit)}',
      )
      ..writeln('  R_NAME=${shellQuote(r.title)}')
      ..writeln('  run_rule ${args.map(shellQuote).join(' ')}');
  }
  b
    ..writeln('}')
    ..write(_watchdogMain);
  return b.toString();
}

/// `watchdog.conf`: channel endpoints, secrets and message templates. Sourced
/// by the script; written chmod 600.
String buildWatchdogConfig(WatchdogSpec spec) {
  final channels = spec.effectiveChannels;
  final b = StringBuffer()
    ..writeln('# Slash watchdog secrets. Keep this file private (chmod 600).')
    ..writeln('HEARTBEAT_URL=${shellQuote(spec.heartbeatUrl.trim())}')
    ..writeln('CH_COUNT=${channels.length}');
  for (var i = 0; i < channels.length; i++) {
    final c = channels[i];
    final n = i + 1;
    final base = buildChannelRequest(c, Placeholder.message(MessageState.firing, Severity.warning), sign: false);
    b
      ..writeln('CH_${n}_NAME=${shellQuote(c.name)}')
      ..writeln('CH_${n}_TYPE=${c.type.name}')
      ..writeln('CH_${n}_MIN=${c.minSeverity.index}')
      ..writeln('CH_${n}_URL=${shellQuote(base.url.toString())}')
      ..writeln('CH_${n}_MODE=${base.escape.name}')
      ..writeln('CH_${n}_HMAC=${shellQuote(base.hmacSecret ?? '')}');
    for (final state in MessageState.values) {
      for (final sev in Severity.values) {
        final req = buildChannelRequest(c, Placeholder.message(state, sev), sign: false);
        final headers = req.headers.entries.map((e) => '${e.key}: ${e.value}').join('\n');
        b
          ..writeln('CH_${n}_H_${state.name}_${sev.name}=${shellQuote(headers)}')
          ..writeln('CH_${n}_B_${state.name}_${sev.name}=${shellQuote(req.body)}');
      }
    }
  }
  return b.toString();
}

const _watchdogPrelude = r'''
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$PATH
export PATH
umask 077
DIR=${SLASH_WD_DIR:-$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)}
STATE=$DIR/state
mkdir -p "$STATE" || exit 1
TAB=$(printf '\t')
CH_COUNT=0
HEARTBEAT_URL=
[ -r "$DIR/watchdog.conf" ] && . "$DIR/watchdog.conf"
''';

const _watchdogEngine = r'''
log() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >> "$DIR/watchdog.log"; }
clean() { printf '%s' "$1" | tr '\t\n\r' '   '; }
cfgq() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }
sq() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }

# Fills a template from T_* env vars. $1 = json | jsonHtml | raw.
render() {
  T_MODE=$1 awk '
function esc(s, m,   i, c, o, n) {
  if (m == "raw") return s
  o = ""; n = length(s)
  for (i = 1; i <= n; i++) {
    c = substr(s, i, 1)
    if (m == "jsonHtml") { if (c == "&") c = "&amp;"; else if (c == "<") c = "&lt;"; else if (c == ">") c = "&gt;" }
    if (c == "\\") c = "\\\\"; else if (c == "\"") c = "\\\""; else if (c == "\n") c = "\\n"; else if (c == "\r") c = "\\r"; else if (c == "\t") c = "\\t"
    o = o c
  }
  return o
}
function rep(s, ph, v,   i, o) {
  o = ""
  while ((i = index(s, ph)) > 0) { o = o substr(s, 1, i - 1) v; s = substr(s, i + length(ph)) }
  return o s
}
BEGIN {
  m = ENVIRON["T_MODE"]; s = ENVIRON["TPL"]
  s = rep(s, "@@TITLE@@", esc(ENVIRON["T_TITLE"], m))
  s = rep(s, "@@TEXT@@", esc(ENVIRON["T_TEXT"], m))
  s = rep(s, "@@SERVER@@", esc(ENVIRON["T_SERVER"], m))
  s = rep(s, "@@RULE@@", esc(ENVIRON["T_RULE"], m))
  s = rep(s, "@@VALUE@@", esc(ENVIRON["T_VALUE"], m))
  s = rep(s, "@@TIME@@", esc(ENVIRON["T_TIME"], m))
  s = rep(s, "@@KEY@@", esc(ENVIRON["T_KEY"], m))
  printf "%s", s
}' </dev/null
}

# POSTs body $3 with header lines $2 to $1; retries 429 / 5xx with backoff.
post() {
  f=$STATE/.body
  printf '%s' "$3" > "$f"
  if [ -n "${SLASH_WD_OUTBOX:-}" ]; then
    pn=$(ls "$SLASH_WD_OUTBOX" 2>/dev/null | wc -l | tr -d ' ')
    { printf '%s\n%s\n\n' "$1" "$2"; cat "$f"; } > "$SLASH_WD_OUTBOX/$((pn + 1)).req"
    CODE=200; return 0
  fi
  a=0; CODE=000
  while [ "$a" -lt 3 ]; do
    [ "$a" -gt 0 ] && sleep $((a * 2))
    if have curl; then
      cfg=$STATE/.curl
      printf 'url = "%s"\n' "$(cfgq "$1")" > "$cfg"
      printf '%s\n' "$2" | while IFS= read -r h; do [ -n "$h" ] && printf 'header = "%s"\n' "$(cfgq "$h")"; done >> "$cfg"
      CODE=$(curl -sS -o /dev/null -w '%{http_code}' -m 15 -X POST --data-binary "@$f" -K "$cfg" 2>/dev/null)
      rm -f "$cfg"
    elif have wget; then
      wargs=
      while IFS= read -r h; do [ -n "$h" ] && wargs="$wargs --header=$(sq "$h")"; done <<EOF
$2
EOF
      out=$(eval "wget -q -S -O /dev/null -T 15 --post-file=\"\$f\" $wargs \"\$1\"" 2>&1)
      CODE=$(printf '%s\n' "$out" | awk '$1 ~ /^HTTP\//{c=$2} END{printf "%03d", c+0}')
    else
      log 'no curl or wget: cannot notify'; return 1
    fi
    case $CODE in
      2??) return 0;;
      429|5??|000|'') ;;
      *) return 1;;
    esac
    a=$((a + 1))
  done
  return 1
}

# Sends the current T_* message to channel $1 using variant $2 (state) / $3 (severity).
send_channel() {
  eval "url=\$CH_$1_URL mode=\$CH_$1_MODE hmac=\$CH_$1_HMAC cname=\$CH_$1_NAME"
  eval "TPL=\$CH_$1_B_$2_$3"; export TPL
  body=$(render "$mode")
  eval "TPL=\$CH_$1_H_$2_$3"
  headers=$(render raw | tr -d '\r' | LC_ALL=C tr -cd '\n\040-\176')
  if [ -n "$hmac" ]; then
    if have openssl; then
      sig=$(printf '%s' "$body" | openssl dgst -sha256 -hmac "$hmac" | sed 's/^.*= *//')
      headers="$headers
X-Slash-Signature: sha256=$sig"
    else
      log "$cname: openssl missing, sending unsigned"
    fi
  fi
  if post "$url" "$headers" "$body"; then return 0; fi
  log "$cname: delivery failed (HTTP $CODE)"
  return 1
}

stamp() { date -u +%Y-%m-%dT%H:%M:%SZ; }
export T_TITLE T_TEXT T_SERVER T_RULE T_VALUE T_TIME T_KEY TPL

sevname() { case $1 in 2) echo critical;; 1) echo warning;; *) echo info;; esac; }
sevtag() { case $1 in 2) echo CRITICAL;; 1) echo WARNING;; *) echo INFO;; esac; }

enqueue() {
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$R_SEVI" "$WD_SERVER_ID:$R_ID" "$(clean "$R_NAME")" \
    "$(clean "${VAL:+$VAL$R_UNIT}")-" "$(clean "${DET:--}")" >> "$STATE/.queue"
}

event() {
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$(date +%s)" "$1" "$R_ID" "$R_SEV" "$(clean "$R_NAME")" "$(clean "${DET:--}")" >> "$DIR/events.log"
}

num_file() { v=$(cat "$1" 2>/dev/null); case $v in ''|*[!0-9]*) echo 0;; *) echo "$v";; esac; }

run_rule() {
  f=$STATE/$R_ID
  bad=0 good=0 since=0 firing=0 lastn=0 ann=0 fired=0 rc=-
  [ -r "$f" ] && read -r bad good since firing lastn ann fired rc < "$f"
  [ "$rc" = - ] && rc=
  if [ "$MODE" = status ]; then
    st=ok; [ "$firing" -eq 1 ] && st=firing
    info=$(cat "$STATE/$R_ID.info" 2>/dev/null)
    printf '%s\t%s\t%s\t%s\t%s\n' "$st" "$R_ID" "$R_SEV" "$R_NAME" "${info:--}"
    return 0
  fi
  if [ "$R_KIND" = container ]; then probe container "$1" "$rc"; [ -n "$VAL" ] && rc=$VAL
  else probe "$R_KIND" "$@"; fi
  case $R_KIND in
    cpu|memory|disk|load)
      if [ -z "$VAL" ]; then ST=nodata
      else ST=$(awk -v v="$VAL" -v t="$R_THR" -v h="$R_HYST" -v f="$firing" 'BEGIN{l=t; if (f == 1) l = t - h; print (v + 0 > l + 0) ? "bad" : "ok"}'); fi;;
    tls)
      if [ "$ST" != bad ] && [ -n "$VAL" ]; then
        ST=$(awk -v v="$VAL" -v t="$R_THR" 'BEGIN{print (v + 0 < t + 0) ? "bad" : "ok"}')
      fi;;
  esac
  [ -n "$ST" ] || ST=nodata
  printf '%s\n' "$(clean "$DET")" > "$STATE/$R_ID.info"
  t=$(date +%s)
  quiet=0
  [ "$(num_file "$STATE/$R_ID.mute")" -gt "$t" ] && quiet=1
  [ "$(num_file "$DIR/maintenance")" -gt "$t" ] && quiet=1
  ack=0; [ -e "$STATE/$R_ID.ack" ] && ack=1
  case $ST in
    bad)
      bad=$((bad + 1)); good=0; [ "$since" -gt 0 ] || since=$t
      if [ "$firing" -eq 0 ]; then
        if [ "$bad" -ge "$R_NEED" ] && [ $((t - since)) -ge "$R_FOR" ]; then
          firing=1; fired=$t; ann=0
          if [ "$quiet" -eq 0 ] && { [ "$lastn" -eq 0 ] || [ $((t - lastn)) -ge "$R_COOL" ]; }; then
            ann=1; lastn=$t; enqueue firing
          fi
          event fired; log "$R_ID fired: $DET"
        fi
      elif [ "$quiet" -eq 0 ] && [ "$ack" -eq 0 ]; then
        if [ "$ann" -eq 0 ] && { [ "$lastn" -eq 0 ] || [ $((t - lastn)) -ge "$R_COOL" ]; }; then
          ann=1; lastn=$t; enqueue firing
        elif [ "$ann" -eq 1 ] && [ "$R_EVERY" -gt 0 ] && [ $((t - lastn)) -ge "$R_EVERY" ]; then
          lastn=$t; enqueue firing
        fi
      fi;;
    ok)
      good=$((good + 1)); bad=0; since=0
      if [ "$firing" -eq 1 ] && [ "$good" -ge "$R_REC" ]; then
        [ "$ann" -eq 1 ] && [ "$R_RES" -eq 1 ] && [ "$quiet" -eq 0 ] && enqueue resolved
        firing=0; ann=0; fired=0
        rm -f "$STATE/$R_ID.ack"
        event resolved; log "$R_ID resolved: $DET"
      fi;;
    *) log "$R_ID no data: $DET";;
  esac
  printf '%s %s %s %s %s %s %s %s\n' "$bad" "$good" "$since" "$firing" "$lastn" "$ann" "$fired" "${rc:--}" > "$f"
}

# One message per host per state per channel; PagerDuty gets one event per rule.
flush() {
  q=$STATE/.queue
  [ -s "$q" ] || return 0
  T_SERVER=$WD_SERVER; T_TIME=$(stamp)
  for st in firing resolved; do
    i=1
    while [ "$i" -le "$CH_COUNT" ]; do
      eval "ctype=\$CH_${i}_TYPE cmin=\$CH_${i}_MIN"
      sel=$STATE/.sel
      awk -F "$TAB" -v s="$st" -v m="$cmin" '$1 == s && $2 + 0 >= m + 0' "$q" > "$sel"
      n=$(wc -l < "$sel" | tr -d ' ')
      if [ "$n" -gt 0 ]; then
        if [ "$n" -eq 1 ] || [ "$ctype" = pagerduty ]; then
          while IFS="$TAB" read -r _s sevi key rname val det; do
            tag=$(sevtag "$sevi"); [ "$st" = resolved ] && tag=RESOLVED
            T_TITLE="[$tag] $WD_SERVER: $rname"; T_TEXT=$det; T_RULE=$rname; T_VALUE=${val%-}; T_KEY=$key
            [ -n "$T_VALUE" ] || T_VALUE=-
            send_channel "$i" "$st" "$(sevname "$sevi")"
          done < "$sel"
        else
          sevi=$(awk -F "$TAB" 'BEGIN{m=0} $2 + 0 > m {m = $2 + 0} END{print m}' "$sel")
          tag=$(sevtag "$sevi"); [ "$st" = resolved ] && tag=RESOLVED
          T_RULE="$n alerts $st"; T_TITLE="[$tag] $WD_SERVER: $T_RULE"; T_VALUE=$n; T_KEY="$WD_SERVER_ID:group"
          T_TEXT=$(awk -F "$TAB" '{printf "- %s: %s\n", $4, $6}' "$sel")
          send_channel "$i" "$st" "$(sevname "$sevi")"
        fi
      fi
      i=$((i + 1))
    done
  done
  rm -f "$q" "$STATE/.sel" "$STATE/.body"
}

heartbeat() {
  [ -n "$HEARTBEAT_URL" ] || return 0
  [ -n "${SLASH_WD_OUTBOX:-}" ] && { printf '%s\n' "$HEARTBEAT_URL" > "$SLASH_WD_OUTBOX/heartbeat"; return 0; }
  if have curl; then
    cfg=$STATE/.hb; printf 'url = "%s"\n' "$(cfgq "$HEARTBEAT_URL")" > "$cfg"
    curl -fsS -m 10 -o /dev/null -K "$cfg" 2>/dev/null || log 'heartbeat failed'
    rm -f "$cfg"
  elif have wget; then
    wget -q -O /dev/null -T 10 "$HEARTBEAT_URL" 2>/dev/null || log 'heartbeat failed'
  fi
}

send_test() {
  T_SERVER=$WD_SERVER; T_TIME=$(stamp); T_RULE='Watchdog test'; T_VALUE=ok; T_KEY="$WD_SERVER_ID:test"
  T_TITLE="[TEST] $WD_SERVER: Watchdog test"
  T_TEXT="The Slash watchdog on $WD_SERVER can reach this channel."
  [ "$CH_COUNT" -gt 0 ] || { echo 'No channels configured.'; return 1; }
  fail=0; i=1
  while [ "$i" -le "$CH_COUNT" ]; do
    eval "cname=\$CH_${i}_NAME ctype=\$CH_${i}_TYPE"
    if send_channel "$i" test info; then
      [ "$ctype" = pagerduty ] && send_channel "$i" resolved info
      echo "ok    $cname (HTTP $CODE)"
    else
      echo "FAIL  $cname (HTTP $CODE)"; fail=1
    fi
    i=$((i + 1))
  done
  return $fail
}

status() {
  last=$(num_file "$DIR/last-run")
  firing=0
  for f in "$STATE"/*; do
    case $f in *.info|*.ack|*.mute|*/.*) continue;; esac
    [ -f "$f" ] || continue
    read -r _b _g _s fl _rest < "$f" 2>/dev/null && [ "${fl:-0}" = 1 ] && firing=$((firing + 1))
  done
  echo "installed=yes"
  echo "version=$WD_VERSION"
  echo "fingerprint=$WD_FINGERPRINT"
  echo "server=$WD_SERVER"
  echo "scheduler=$(cat "$DIR/scheduler" 2>/dev/null || echo none)"
  echo "last_run=$last"
  echo "now=$(date +%s)"
  echo "firing=$firing"
  echo "channels=$CH_COUNT"
  echo "heartbeat=$([ -n "$HEARTBEAT_URL" ] && echo yes || echo no)"
  echo "maintenance_until=$(num_file "$DIR/maintenance")"
  echo "curl=$(have curl && echo yes || echo no)"
  echo
  echo '== rules'
  rules
  echo '== events'
  tail -n 30 "$DIR/events.log" 2>/dev/null
  echo '== log'
  tail -n 20 "$DIR/watchdog.log" 2>/dev/null
}
''';

const _watchdogMain = r'''
MODE=run
case ${1:-} in
  --status) MODE=status; status; exit 0;;
  --test) MODE=test; send_test; exit $?;;
  --version) echo "$WD_VERSION"; exit 0;;
  ''|--run) ;;
  *) echo 'usage: watchdog.sh [--status | --test | --version]' >&2; exit 2;;
esac

LOCK=$DIR/.lock
if ! mkdir "$LOCK" 2>/dev/null; then
  if [ -n "$(find "$LOCK" -maxdepth 0 -mmin +5 2>/dev/null)" ]; then
    rmdir "$LOCK" 2>/dev/null; mkdir "$LOCK" 2>/dev/null || exit 0
  else
    exit 0
  fi
fi
trap 'rmdir "$LOCK" 2>/dev/null' EXIT INT TERM

rules
flush
heartbeat
date +%s > "$DIR/last-run"
for f in watchdog.log events.log; do
  if [ -f "$DIR/$f" ] && [ "$(wc -l < "$DIR/$f" | tr -d ' ')" -gt 1000 ]; then
    tail -n 500 "$DIR/$f" > "$DIR/$f.tmp" && mv "$DIR/$f.tmp" "$DIR/$f"
  fi
done
exit 0
''';

// ---------------------------------------------------------------------------
// Install / uninstall / status over SSH
// ---------------------------------------------------------------------------

/// Writes the script, chmods the directory and schedules it every minute
/// (systemd user timer with linger, else crontab). The config with secrets is
/// uploaded separately over stdin, never on a command line.
String installCommand(String script) =>
    '''
set -e
D="$watchdogDir"
mkdir -p "\$D/state"
chmod 700 "\$HOME/.slash" "\$D"
printf '%s' ${shellQuote(script)} > "\$D/watchdog.sh.new"
chmod 700 "\$D/watchdog.sh.new"
mv "\$D/watchdog.sh.new" "\$D/watchdog.sh"
[ -f "\$D/watchdog.conf" ] && chmod 600 "\$D/watchdog.conf"
set +e
$_scheduleCommand
''';

const _scheduleCommand = r'''
sched=none
U="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
if command -v systemctl >/dev/null 2>&1 && systemctl --user show-environment >/dev/null 2>&1; then
  me=$(id -un)
  loginctl enable-linger "$me" >/dev/null 2>&1
  if loginctl show-user "$me" -p Linger 2>/dev/null | grep -q 'Linger=yes'; then
    mkdir -p "$U"
    printf '%s\n' '[Unit]' 'Description=Slash watchdog' '' '[Service]' 'Type=oneshot' \
      'ExecStart=%h/.slash/watchdog/watchdog.sh' > "$U/slash-watchdog.service"
    printf '%s\n' '[Unit]' 'Description=Run the Slash watchdog every minute' '' '[Timer]' \
      'OnCalendar=*-*-* *:*:00' 'AccuracySec=5s' '' '[Install]' 'WantedBy=timers.target' > "$U/slash-watchdog.timer"
    systemctl --user daemon-reload && systemctl --user enable --now slash-watchdog.timer >/dev/null 2>&1 && sched=systemd
  fi
fi
if [ "$sched" = systemd ]; then
  if crontab -l 2>/dev/null | grep -q slash-watchdog; then
    crontab -l 2>/dev/null | grep -v slash-watchdog | crontab -
  fi
elif command -v crontab >/dev/null 2>&1; then
  { crontab -l 2>/dev/null | grep -v slash-watchdog; echo "* * * * * \"$D/watchdog.sh\" >/dev/null 2>&1 # slash-watchdog"; } | crontab - && sched=cron
fi
echo "$sched" > "$D/scheduler"
"$D/watchdog.sh" >/dev/null 2>&1
echo "scheduler=$sched"
[ "$sched" != none ]
''';

/// Removes the timer / cron entry and the watchdog directory.
const uninstallCommand = r'''
U="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
if command -v systemctl >/dev/null 2>&1; then
  systemctl --user disable --now slash-watchdog.timer >/dev/null 2>&1
  rm -f "$U/slash-watchdog.service" "$U/slash-watchdog.timer"
  systemctl --user daemon-reload >/dev/null 2>&1
fi
if command -v crontab >/dev/null 2>&1 && crontab -l 2>/dev/null | grep -q slash-watchdog; then
  crontab -l 2>/dev/null | grep -v slash-watchdog | crontab -
fi
rm -rf "$HOME/.slash/watchdog"
rmdir "$HOME/.slash" 2>/dev/null
echo removed
''';

/// Prints `--status`, or `installed=no`.
const statusCommand = r'''
if [ -x "$HOME/.slash/watchdog/watchdog.sh" ]; then "$HOME/.slash/watchdog/watchdog.sh" --status; else echo installed=no; fi
''';

const testCommand = r'"$HOME/.slash/watchdog/watchdog.sh" --test';

/// Marks a firing rule as acknowledged so the watchdog stops reminding.
String ackCommand(String ruleId) =>
    '[ -d "$watchdogDir/state" ] && touch "$watchdogDir/state/${_id(ruleId)}.ack"; true';

/// Silences one rule until [until] (null clears).
String muteCommand(String ruleId, DateTime? until) => until == null
    ? 'rm -f "$watchdogDir/state/${_id(ruleId)}.mute"; true'
    : '[ -d "$watchdogDir/state" ] && printf \'%s\\n\' ${until.millisecondsSinceEpoch ~/ 1000} > "$watchdogDir/state/${_id(ruleId)}.mute"; true';

/// Maintenance window for the whole server (null clears).
String maintenanceCommand(DateTime? until) => until == null
    ? 'rm -f "$watchdogDir/maintenance"; true'
    : '[ -d "$watchdogDir" ] && printf \'%s\\n\' ${until.millisecondsSinceEpoch ~/ 1000} > "$watchdogDir/maintenance"; true';

/// Shell lines that write [content] to `watchdog.conf` (mode 600) when fed to
/// a shell's stdin. Base64 keeps lines short for a PTY.
String configUploadScript(String content, String marker) {
  final b64 = base64.encode(utf8.encode(content));
  final lines = [for (var i = 0; i < b64.length; i += 76) b64.substring(i, (i + 76).clamp(0, b64.length))];
  return [
    'stty -echo 2>/dev/null; umask 077; mkdir -p "$watchdogDir"',
    "base64 -d > \"$watchdogDir/watchdog.conf.new\" <<'$marker'",
    ...lines,
    marker,
    '[ -s "$watchdogDir/watchdog.conf.new" ] && chmod 600 "$watchdogDir/watchdog.conf.new" && '
        'mv "$watchdogDir/watchdog.conf.new" "$watchdogDir/watchdog.conf"; '
        'echo ${marker}_RC_\$((\$? + 0))',
    '',
  ].join('\n');
}

/// Parsed `watchdog.sh --status`.
@immutable
class WatchdogStatus {
  const WatchdogStatus({
    required this.installed,
    this.version,
    this.fingerprint,
    this.scheduler = 'none',
    this.lastRun,
    this.serverNow,
    this.firing = 0,
    this.channels = 0,
    this.heartbeat = false,
    this.maintenanceUntil,
    this.hasCurl = true,
    this.rules = const [],
    this.events = const [],
    this.log = const [],
    this.raw = '',
  });

  final bool installed;
  final int? version;
  final String? fingerprint;
  final String scheduler;
  final DateTime? lastRun;
  final DateTime? serverNow;
  final int firing;
  final int channels;
  final bool heartbeat;
  final DateTime? maintenanceUntil;
  final bool hasCurl;
  final List<WatchdogRuleState> rules;
  final List<WatchdogEvent> events;
  final List<String> log;
  final String raw;

  /// No run in the last three minutes (by the server's clock).
  bool get stale =>
      installed &&
      (lastRun == null || (serverNow != null && serverNow!.difference(lastRun!) > const Duration(minutes: 3)));
}

@immutable
class WatchdogRuleState {
  const WatchdogRuleState({
    required this.firing,
    required this.ruleId,
    required this.severity,
    required this.name,
    required this.detail,
  });

  final bool firing;
  final String ruleId;
  final Severity severity;
  final String name;
  final String detail;
}

@immutable
class WatchdogEvent {
  const WatchdogEvent({
    required this.at,
    required this.fired,
    required this.ruleId,
    required this.severity,
    required this.name,
    required this.detail,
  });

  final DateTime at;
  final bool fired;
  final String ruleId;
  final Severity severity;
  final String name;
  final String detail;
}

WatchdogStatus parseWatchdogStatus(String output) {
  final kv = <String, String>{};
  final rules = <WatchdogRuleState>[];
  final events = <WatchdogEvent>[];
  final log = <String>[];
  var section = '';
  DateTime? epoch(String? s) {
    final n = int.tryParse(s ?? '');
    return n == null || n <= 0 ? null : DateTime.fromMillisecondsSinceEpoch(n * 1000);
  }

  for (final line in const LineSplitter().convert(output)) {
    if (line.startsWith('== ')) {
      section = line.substring(3).trim();
      continue;
    }
    if (section.isEmpty) {
      final i = line.indexOf('=');
      if (i > 0) kv[line.substring(0, i).trim()] = line.substring(i + 1).trim();
      continue;
    }
    final f = line.split('\t');
    switch (section) {
      case 'rules' when f.length >= 5:
        rules.add(
          WatchdogRuleState(
            firing: f[0] == 'firing',
            ruleId: f[1],
            severity: Severity.parse(f[2]),
            name: f[3],
            detail: f.sublist(4).join(' '),
          ),
        );
      case 'events' when f.length >= 6:
        final at = epoch(f[0]);
        if (at != null) {
          events.add(
            WatchdogEvent(
              at: at,
              fired: f[1] == 'fired',
              ruleId: f[2],
              severity: Severity.parse(f[3]),
              name: f[4],
              detail: f.sublist(5).join(' '),
            ),
          );
        }
      case 'log' when line.trim().isNotEmpty:
        log.add(line);
    }
  }
  return WatchdogStatus(
    installed: kv['installed'] == 'yes',
    version: int.tryParse(kv['version'] ?? ''),
    fingerprint: kv['fingerprint'],
    scheduler: kv['scheduler'] ?? 'none',
    lastRun: epoch(kv['last_run']),
    serverNow: epoch(kv['now']),
    firing: int.tryParse(kv['firing'] ?? '') ?? 0,
    channels: int.tryParse(kv['channels'] ?? '') ?? 0,
    heartbeat: kv['heartbeat'] == 'yes',
    maintenanceUntil: epoch(kv['maintenance_until']),
    hasCurl: kv['curl'] != 'no',
    rules: rules,
    events: events,
    log: log,
    raw: output,
  );
}
