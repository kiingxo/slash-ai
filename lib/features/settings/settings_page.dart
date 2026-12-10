import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:url_launcher/url_launcher.dart';

import '../agent/autopilot.dart';
import '../../ai/ai_settings.dart';
import '../../app/routes.dart';
import '../../core/config/env.dart';
import '../../core/storage/prefs.dart';
import '../../core/storage/vault.dart';
import '../../design/design.dart';
import '../../github/github_state.dart';
import '../../ops/ops_state.dart';
import '../agent/agent_state.dart';
import '../shell/page_scaffold.dart';
import 'connect_widgets.dart';
import 'theme_state.dart';

class SettingsPage extends ConsumerWidget {
  const SettingsPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = context.palette;
    final theme = ref.watch(themeModeProvider);
    final ai = ref.watch(aiSettingsProvider).value;
    final servers = ref.watch(serversProvider);
    final sessions = ref.watch(agentSessionsProvider);

    Widget section(String title, String? subtitle, Widget child, {IconData? icon}) => Padding(
      padding: const EdgeInsets.only(bottom: Space.lg),
      child: Panel(
        padding: const EdgeInsets.all(Space.lg),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                if (icon != null) ...[Icon(icon, size: 20, color: p.accent), const SizedBox(width: Space.sm)],
                Text(title, style: context.text.titleMedium),
              ],
            ),
            if (subtitle != null) ...[
              const SizedBox(height: 4),
              Text(subtitle, style: TextStyle(color: p.textMuted)),
            ],
            const SizedBox(height: Space.md),
            child,
          ],
        ),
      ),
    );

    return PageScaffold(
      title: 'Settings',
      showBack: true,
      body: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 760),
          child: ListView(
            padding: const EdgeInsets.fromLTRB(Space.lg, Space.md, Space.lg, Space.xxl),
            children: [
              section(
                'AI model',
                ai?.isReady ?? false
                    ? 'Active: ${ai!.active.info.name} · ${ai.active.model}'
                    : 'Connect a provider to use the agent, reviews and diagnosis.',
                const ProviderEditor(),
                icon: Icons.auto_awesome_rounded,
              ),
              section(
                'Incident autopilot',
                'When an alert fires, an agent investigates the server read-only right away: timeline, '
                    'log patterns, metrics. You open the app to a likely cause and a fix to approve.',
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  value: ref.watch(autopilotEnabledProvider),
                  onChanged: (v) => ref.read(autopilotEnabledProvider.notifier).set(v),
                  title: const Text('Investigate new incidents automatically'),
                ),
                icon: Icons.radar_rounded,
              ),
              section(
                'GitHub',
                'Repositories, pull requests, issues and Actions.',
                const GitHubConnect(),
                icon: Icons.hub_outlined,
              ),
              section(
                'Appearance',
                null,
                SegmentedButton<ThemeMode>(
                  segments: const [
                    ButtonSegment(value: ThemeMode.dark, icon: Icon(Icons.dark_mode_outlined), label: Text('Dark')),
                    ButtonSegment(value: ThemeMode.light, icon: Icon(Icons.light_mode_outlined), label: Text('Light')),
                    ButtonSegment(value: ThemeMode.system, icon: Icon(Icons.brightness_auto_outlined), label: Text('System')),
                  ],
                  selected: {theme},
                  onSelectionChanged: (s) => ref.read(themeModeProvider.notifier).set(s.first),
                ),
                icon: Icons.palette_outlined,
              ),
              section(
                'Data on this device',
                '${sessions.length} agent session${sessions.length == 1 ? '' : 's'} · ${servers.length} server${servers.length == 1 ? '' : 's'}. '
                    'Keys, tokens and server secrets live in the system keychain; nothing is sent anywhere except the services you connect.',
                Wrap(
                  spacing: Space.sm,
                  runSpacing: Space.sm,
                  children: [
                    OutlinedButton.icon(
                      onPressed: sessions.isEmpty ? null : () => ref.read(agentSessionsProvider.notifier).clearAll(),
                      icon: const Icon(Icons.history_toggle_off_rounded),
                      label: const Text('Clear agent history'),
                    ),
                    OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(foregroundColor: p.danger),
                      onPressed: () async {
                        final ok = await confirm(
                          context,
                          title: 'Reset Slash?',
                          message: 'Removes every key, token, server, session and preference from this device. This cannot be undone.',
                          confirmLabel: 'Reset everything',
                          destructive: true,
                        );
                        if (!ok) return;
                        await ref.read(vaultProvider).wipe();
                        await ref.read(prefsProvider).clear();
                        ref
                          ..invalidate(aiSettingsProvider)
                          ..invalidate(githubSessionProvider)
                          ..invalidate(workspaceProvider)
                          ..invalidate(serversProvider)
                          ..invalidate(agentSessionsProvider)
                          ..invalidate(themeModeProvider);
                        if (context.mounted) context.go(Routes.onboarding);
                      },
                      icon: const Icon(Icons.restart_alt_rounded),
                      label: const Text('Reset everything'),
                    ),
                  ],
                ),
                icon: Icons.shield_outlined,
              ),
              Padding(
                padding: const EdgeInsets.only(top: Space.sm),
                child: Column(
                  children: [
                    Text('${Env.appName} ${Env.version}', style: TextStyle(color: p.textFaint)),
                    TextButton(
                      onPressed: () => launchUrl(Uri.parse('https://github.com/kiingxo/slash-ai')),
                      child: const Text('Source on GitHub'),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
