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
          for (final g in KitGroup.values) ...[
            SectionHeader(
              g.label,
              accent: g == KitGroup.recon,
              trailing: Text(_where(g), style: SlashTheme.mono(size: 11, color: p.textFaint)),
            ),
            LayoutBuilder(
              builder: (context, c) {
                final cols = c.maxWidth > 700 ? 6 : 3;
                final w = (c.maxWidth - (cols - 1) * 6) / cols;
                return Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final t in kitTools.where((t) => t.group == g)) SizedBox(width: w, child: _Tile(tool: t)),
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

/// Where a group's tools run, in a few words.
String _where(KitGroup g) => switch (g) {
  KitGroup.recon => 'phone or server',
  KitGroup.probe => 'over ssh',
  KitGroup.decode => 'offline',
};

class _Tile extends StatelessWidget {
  const _Tile({required this.tool});

  final KitTool tool;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Material(
      color: p.surface,
      shape: RoundedRectangleBorder(
        borderRadius: const BorderRadius.all(Radii.md),
        side: BorderSide(color: p.border),
      ),
      child: InkWell(
        customBorder: const RoundedRectangleBorder(borderRadius: BorderRadius.all(Radii.md)),
        onTap: () => context.push(Routes.kitTool(tool.id)),
        child: SizedBox(
          height: 72,
          child: Stack(
            children: [
              Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(tool.icon, size: 20, color: p.accent),
                    const SizedBox(height: 6),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      child: Text(
                        tool.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 12.5),
                      ),
                    ),
                  ],
                ),
              ),
              if (tool.server)
                Positioned(
                  top: 6,
                  right: 8,
                  child: Text(tool.phone ? '⇄' : 'ssh', style: SlashTheme.mono(size: 9.5, color: p.textFaint)),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
