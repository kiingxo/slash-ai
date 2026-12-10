import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../ai/agent/prompts.dart';
import '../../app/routes.dart';
import '../../design/design.dart';
import '../../ops/audit.dart';
import '../../ops/models.dart';
import '../../ops/ops_state.dart';
import '../../ops/parsers.dart' show shellQuote;
import '../../ops/security_check.dart';
import '../agent/agent_state.dart';
import '../agent/env_picker.dart';
import 'ops_widgets.dart';

final securityCheckProvider = FutureProvider.autoDispose.family<List<SecurityFinding>, String>((ref, serverId) async {
  final pool = ref.read(sshPoolProvider);
  final conn = await pool.connect(serverId);
  final r = await conn.run('sh -c ${shellQuote(securityScript)}', timeout: const Duration(seconds: 90));
  final server = ref.read(serversProvider).where((s) => s.id == serverId).firstOrNull;
  ref
      .read(auditLogProvider.notifier)
      .record(
        serverId: serverId,
        serverName: server?.name ?? serverId,
        source: AuditSource.manual,
        command: '# security check (read-only)',
        exitCode: r.exitCode,
        elapsed: r.elapsed,
      );
  return parseSecurity(r.stdout);
});

Future<void> showSecuritySheet(BuildContext context, ServerProfile server) => showOpsSheet<void>(
  context,
  title: 'Security · ${server.name}',
  builder: (_) => SheetBody(child: _SecuritySheet(server: server)),
);

class _SecuritySheet extends ConsumerWidget {
  const _SecuritySheet({required this.server});

  final ServerProfile server;

  void _fix(BuildContext context, WidgetRef ref, List<SecurityFinding> findings) {
    final items = findings
        .map((f) => '- ${f.title}. ${f.detail}${f.fix == null ? '' : ' Suggested: `${f.fix}`'}')
        .join('\n');
    final prompt =
        'A security check on this server found:\n$items\n\n'
        'Verify each finding yourself first. Then fix them one at a time, safest first. '
        'Before touching SSH settings, confirm key login works so I cannot be locked out, and validate config (sshd -t) before reloading. '
        'Do not reboot without asking.';
    final id = startAgent(ref, mode: AgentMode.ops, prompt: prompt, target: serverTarget(server.id));
    Navigator.of(context).pop();
    context.go(Routes.agentSession(id));
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = context.palette;
    final check = ref.watch(securityCheckProvider(server.id));
    return check.when(
      loading: () => Padding(
        padding: const EdgeInsets.symmetric(vertical: Space.xl),
        child: Column(
          children: [
            const LinearProgressIndicator(minHeight: 1),
            const SizedBox(height: Space.md),
            Text(
              'Checking SSH, updates, firewall, ports and accounts… (read-only)',
              style: TextStyle(color: p.textMuted),
            ),
          ],
        ),
      ),
      error: (e, _) => Text('$e', style: SlashTheme.mono(size: 12, color: p.danger)),
      data: (findings) {
        final score = securityScore(findings);
        final actionable = findings.where((f) => f.posture == Posture.bad || f.posture == Posture.warn).toList();
        final tone = score >= 90 ? p.success : (score >= 60 ? p.warning : p.danger);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                SizedBox.square(
                  dimension: 64,
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      SizedBox.expand(
                        child: CircularProgressIndicator(
                          value: score / 100,
                          strokeWidth: 4,
                          color: tone,
                          backgroundColor: p.raised,
                        ),
                      ),
                      Text('$score', style: SlashTheme.mono(size: 18, color: tone)),
                    ],
                  ),
                ),
                const SizedBox(width: Space.md),
                Expanded(
                  child: Text(
                    actionable.isEmpty
                        ? 'Nothing to fix. This box is in good shape.'
                        : '${actionable.length} thing${actionable.length == 1 ? '' : 's'} to fix. The check only read state; nothing changed.',
                    style: TextStyle(color: p.textMuted, height: 1.4),
                  ),
                ),
                IconButton(
                  tooltip: 'Run again',
                  onPressed: () => ref.invalidate(securityCheckProvider(server.id)),
                  icon: const Icon(Icons.refresh_rounded),
                ),
              ],
            ),
            const SizedBox(height: Space.md),
            for (final f in findings) _Finding(f),
            if (actionable.isNotEmpty) ...[
              const SizedBox(height: Space.md),
              FilledButton.icon(
                onPressed: () => _fix(context, ref, actionable),
                icon: const Icon(Icons.auto_fix_high_rounded, size: 18),
                label: const Text('Have the agent harden it'),
              ),
              const SizedBox(height: 4),
              Text(
                'It works within this server’s autonomy setting, so changes still wait for your approval if you set it that way.',
                textAlign: TextAlign.center,
                style: TextStyle(color: p.textFaint, fontSize: 11.5),
              ),
            ],
          ],
        );
      },
    );
  }
}

class _Finding extends StatelessWidget {
  const _Finding(this.f);

  final SecurityFinding f;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final (icon, color) = switch (f.posture) {
      Posture.bad => (Icons.error_rounded, p.danger),
      Posture.warn => (Icons.warning_amber_rounded, p.warning),
      Posture.info => (Icons.info_outline_rounded, p.textFaint),
      Posture.good => (Icons.check_circle_outline_rounded, p.success),
    };
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 7),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 18, color: color),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  f.title,
                  style: TextStyle(
                    fontWeight: FontWeight.w600,
                    color: f.posture == Posture.good ? p.textMuted : p.text,
                  ),
                ),
                if (f.detail.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(f.detail, style: TextStyle(color: p.textMuted, fontSize: 12.5, height: 1.4)),
                  ),
                if (f.fix != null)
                  InkWell(
                    onTap: () {
                      Clipboard.setData(ClipboardData(text: f.fix!));
                      showToast(context, 'Fix command copied');
                    },
                    child: Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        '\$ ${f.fix}',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: SlashTheme.mono(size: 11, color: p.accent),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
