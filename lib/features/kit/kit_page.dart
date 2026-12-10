import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../ai/agent/prompts.dart';
import '../../app/routes.dart';
import '../../design/design.dart';
import '../../kit/kit_state.dart';
import '../../kit/kit_tools.dart';
import '../../ops/ops_state.dart';
import '../agent/agent_state.dart';
import '../agent/agent_widgets.dart';
import '../shell/page_scaffold.dart';
import 'console.dart';

/// The operator's kit: recon, probes and decoders, and an agent that can
/// chain them for you.
class KitPage extends ConsumerWidget {
  const KitPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = context.palette;
    final history = ref.watch(kitConsoleProvider);
    final servers = ref.watch(serversProvider);
    final pad = context.isCompact ? Space.md : Space.lg;
    return PageScaffold(
      title: 'Kit',
      subtitle: servers.isEmpty
          ? '${kitTools.length} tools · from this phone'
          : '${kitTools.length} tools · from this phone or ${servers.length} server${servers.length == 1 ? '' : 's'}',
      body: ListView(
        padding: EdgeInsets.fromLTRB(pad, Space.md, pad, Space.xxl),
        children: [
          Composer(
            hint: servers.isEmpty
                ? 'Ask: is example.com’s TLS and DNS set up right?'
                : 'Ask: why is example.com slow from ${servers.first.name}?',
            onSubmit: (text) {
              final id = startAgent(
                ref,
                mode: AgentMode.ops,
                prompt:
                    '$text\n\nUse the network tools (dns_lookup, http_probe, tls_inspect, port_check, whois, net_probe) '
                    'and compare vantage points (this phone vs my servers) where it helps. Report findings with evidence.',
              );
              context.go(Routes.agentSession(id));
            },
          ),
          const SizedBox(height: 6),
          Text(
            'The agent runs these same tools, chains them and compares vantage points.',
            style: TextStyle(color: p.textFaint, fontSize: 12),
          ),
          for (final g in KitGroup.values) ...[
            SectionHeader(g.label, accent: g == KitGroup.recon),
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(g.blurb, style: TextStyle(color: p.textFaint, fontSize: 12)),
            ),
            LayoutBuilder(
              builder: (context, c) {
                final cols = c.maxWidth > 700 ? 4 : 2;
                final w = (c.maxWidth - (cols - 1) * 8) / cols;
                return Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final t in kitTools.where((t) => t.group == g))
                      SizedBox(
                        width: w,
                        child: _Tile(tool: t),
                      ),
                  ],
                );
              },
            ),
          ],
          if (history.isNotEmpty) ...[
            SectionHeader(
              'console',
              trailing: SectionLink('clear', onTap: () => ref.read(kitConsoleProvider.notifier).clear()),
            ),
            for (final e in history.take(8))
              GestureDetector(
                onTap: () => context.push(Routes.kitTool(e.tool.id)),
                child: KitConsoleBlock(entry: e),
              ),
          ],
        ],
      ),
    );
  }
}

class _Tile extends StatelessWidget {
  const _Tile({required this.tool});

  final KitTool tool;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Material(
      color: p.surface,
      shape: RoundedRectangleBorder(
        borderRadius: const BorderRadius.all(Radii.lg),
        side: BorderSide(color: p.border),
      ),
      child: InkWell(
        customBorder: const RoundedRectangleBorder(borderRadius: BorderRadius.all(Radii.lg)),
        onTap: () => context.push(Routes.kitTool(tool.id)),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(tool.icon, size: 18, color: p.accent),
                  const Spacer(),
                  if (tool.server) Text(tool.phone ? '⇄' : 'ssh', style: SlashTheme.mono(size: 10, color: p.textFaint)),
                ],
              ),
              const SizedBox(height: 10),
              Text(tool.title, style: const TextStyle(fontWeight: FontWeight.w600)),
              const SizedBox(height: 2),
              Text(
                tool.blurb,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: p.textMuted, fontSize: 12, height: 1.3),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
