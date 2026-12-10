import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/storage/prefs.dart';

/// Who started a command on a server.
enum AuditSource {
  agent('agent'),
  manual('you'),
  fleet('fleet run'),
  runbook('runbook'),
  delegate('delegate'),
  action('action'),
  remote('workspace'),
  kit('kit'),
  sentinel('sentinel');

  const AuditSource(this.label);

  final String label;
}

/// One command Slash ran on a server.
class AuditEntry {
  const AuditEntry({
    required this.at,
    required this.serverId,
    required this.serverName,
    required this.source,
    required this.command,
    this.exitCode,
    this.elapsedMs,
    this.context,
  });

  final DateTime at;
  final String serverId;
  final String serverName;
  final AuditSource source;
  final String command;
  final int? exitCode;
  final int? elapsedMs;

  /// Session, runbook or run that issued it.
  final String? context;

  bool get failed => exitCode != null && exitCode != 0;

  Map<String, Object?> toJson() => {
    'at': at.toIso8601String(),
    'server': serverId,
    'name': serverName,
    'src': source.name,
    'cmd': command,
    'exit': ?exitCode,
    'ms': ?elapsedMs,
    'ctx': ?context,
  };

  static AuditEntry? fromJson(Object? j) {
    if (j is! Map) return null;
    final at = DateTime.tryParse('${j['at']}');
    if (at == null) return null;
    return AuditEntry(
      at: at,
      serverId: '${j['server']}',
      serverName: '${j['name'] ?? ''}',
      source: AuditSource.values.where((s) => s.name == j['src']).firstOrNull ?? AuditSource.manual,
      command: '${j['cmd']}',
      exitCode: (j['exit'] as num?)?.toInt(),
      elapsedMs: (j['ms'] as num?)?.toInt(),
      context: j['ctx'] as String?,
    );
  }

  /// One line, for export: `2026-12-10T21:03:11 api-1 agent exit=0 12ms  nginx -t`.
  String toLine() =>
      '${at.toIso8601String()} $serverName ${source.label} exit=${exitCode ?? '-'} ${elapsedMs ?? '-'}ms${context == null ? '' : ' [$context]'}  ${command.replaceAll('\n', r'\n')}';
}

/// The local, append-only record of commands run on servers.
class AuditLog extends Notifier<List<AuditEntry>> {
  static const _key = 'audit.log';
  static const _max = 2000;
  Timer? _flush;

  @override
  List<AuditEntry> build() {
    ref.onDispose(() => _flush?.cancel());
    final raw = ref.read(prefsProvider).json(_key);
    return [
      if (raw is List)
        for (final j in raw) ?AuditEntry.fromJson(j),
    ];
  }

  void record({
    required String serverId,
    required String serverName,
    required AuditSource source,
    required String command,
    int? exitCode,
    Duration? elapsed,
    String? context,
  }) {
    final entry = AuditEntry(
      at: DateTime.now(),
      serverId: serverId,
      serverName: serverName,
      source: source,
      command: command.length > 4000 ? '${command.substring(0, 4000)}…' : command,
      exitCode: exitCode,
      elapsedMs: elapsed?.inMilliseconds,
      context: context,
    );
    final next = [entry, ...state];
    state = next.length > _max ? next.sublist(0, _max) : next;
    _flush?.cancel();
    _flush = Timer(const Duration(seconds: 2), () => ref.read(prefsProvider).setJson(_key, [for (final e in state) e.toJson()]));
  }

  Future<void> clear() async {
    state = const [];
    await ref.read(prefsProvider).setJson(_key, const <Object>[]);
  }
}

final auditLogProvider = NotifierProvider<AuditLog, List<AuditEntry>>(AuditLog.new);
