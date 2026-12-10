import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../ops/audit.dart';
import '../ops/ops_state.dart';
import '../ops/parsers.dart' show shellQuote;
import 'kit_tools.dart';
import 'net.dart';

/// One run in the console history.
class KitEntry {
  KitEntry({required this.tool, required this.input, required this.where, required this.at});

  final KitTool tool;
  final String input;

  /// `phone` or a server name.
  final String where;
  final DateTime at;
  KitResult? result;
  String? error;
  Duration? took;

  bool get running => result == null && error == null;

  String get prompt => '${tool.id}${input.trim().isEmpty ? '' : ' ${input.trim()}'} @$where';

  String get transcript =>
      ['\$ $prompt', if (error != null) 'error: $error', if (result != null) result!.text].join('\n');
}

class KitConsole extends Notifier<List<KitEntry>> {
  @override
  List<KitEntry> build() => const [];

  /// Runs [tool] from the phone, or from [serverId] over SSH.
  Future<KitEntry> run(KitTool tool, String input, {String? serverId}) async {
    final server = serverId == null ? null : ref.read(serversProvider).where((s) => s.id == serverId).firstOrNull;
    final entry = KitEntry(tool: tool, input: input, where: server?.name ?? 'phone', at: DateTime.now());
    state = [entry, ...state.take(39)];
    final sw = Stopwatch()..start();
    try {
      entry.result = await tool.run(
        KitRun(
          input,
          serverName: server?.name,
          exec: server == null ? null : (cmd) => _exec(server.id, server.name, cmd),
        ),
      );
    } on Object catch (e) {
      entry.error = '$e'.replaceFirst(RegExp(r'^(Invalid argument\(s\)|Bad state|Exception): '), '');
    }
    entry.took = sw.elapsed;
    if (ref.mounted) state = [...state];
    return entry;
  }

  Future<String> _exec(String serverId, String name, String command) async {
    final conn = await ref.read(sshPoolProvider).connect(serverId);
    final r = await conn.run('sh -c ${shellQuote(command)}', timeout: const Duration(seconds: 60));
    ref
        .read(auditLogProvider.notifier)
        .record(
          serverId: serverId,
          serverName: name,
          source: AuditSource.kit,
          command: command,
          exitCode: r.exitCode,
          elapsed: r.elapsed,
        );
    return [r.stdout, r.stderr].where((s) => s.trim().isNotEmpty).join('\n');
  }

  void clear() => state = const [];
}

final kitConsoleProvider = NotifierProvider<KitConsole, List<KitEntry>>(KitConsole.new);
