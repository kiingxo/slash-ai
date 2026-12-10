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
import '../ops/ops_widgets.dart';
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

    final github = ref.watch(githubSessionProvider).value;

    Future<void> sheet(String title, Widget child) => showOpsSheet<void>(
      context,
      title: title,
      builder: (_) => SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(Space.lg, Space.xs, Space.lg, Space.xl),
        child: child,
      ),
    );

    Future<void> reset() async {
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
    }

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
              RuledList(
                children: [
                  _Row(
                    icon: Icons.auto_awesome_rounded,
                    title: 'AI model',
                    value: ai?.isReady ?? false ? '${ai!.active.info.name} · ${ai.active.model}' : 'Not connected',
                    attention: !(ai?.isReady ?? false),
                    onTap: () => sheet('AI model', ProviderEditor(onSaved: () => Navigator.maybePop(context))),
                  ),
                  _Row(
                    icon: Icons.hub_outlined,
                    title: 'GitHub',
                    value: github == null ? 'Not linked (optional)' : 'Signed in as ${github.user.login}',
                    onTap: () => sheet('GitHub', const GitHubConnect()),
                  ),
                  _Row(
                    icon: Icons.radar_rounded,
                    title: 'Incident autopilot',
                    value: 'Investigate new incidents read-only',
                    trailing: Switch(
                      value: ref.watch(autopilotEnabledProvider),
                      onChanged: (v) => ref.read(autopilotEnabledProvider.notifier).set(v),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: Space.md),
              SegmentedButton<ThemeMode>(
                showSelectedIcon: false,
                segments: const [
                  ButtonSegment(value: ThemeMode.dark, icon: Icon(Icons.dark_mode_outlined), label: Text('Dark')),
                  ButtonSegment(value: ThemeMode.light, icon: Icon(Icons.light_mode_outlined), label: Text('Light')),
                  ButtonSegment(value: ThemeMode.system, icon: Icon(Icons.brightness_auto_outlined), label: Text('System')),
                ],
                selected: {theme},
                onSelectionChanged: (s) => ref.read(themeModeProvider.notifier).set(s.first),
              ),
              const SizedBox(height: Space.md),
              RuledList(
                children: [
                  _Row(
                    icon: Icons.shield_outlined,
                    title: 'Data on this device',
                    value:
                        '${sessions.length} session${sessions.length == 1 ? '' : 's'} · ${servers.length} server${servers.length == 1 ? '' : 's'}',
                    onTap: () => sheet(
                      'Data on this device',
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Text(
                            'Keys, tokens and server secrets live in the system keychain. '
                            'Nothing is sent anywhere except the services you connect.',
                            style: TextStyle(color: p.textMuted),
                          ),
                          const SizedBox(height: Space.md),
                          OutlinedButton.icon(
                            onPressed: sessions.isEmpty
                                ? null
                                : () {
                                    ref.read(agentSessionsProvider.notifier).clearAll();
                                    Navigator.maybePop(context);
                                  },
                            icon: const Icon(Icons.history_toggle_off_rounded),
                            label: const Text('Clear agent history'),
                          ),
                          const SizedBox(height: Space.sm),
                          OutlinedButton.icon(
                            style: OutlinedButton.styleFrom(foregroundColor: p.danger),
                            onPressed: () async {
                              await Navigator.maybePop(context);
                              await reset();
                            },
                            icon: const Icon(Icons.restart_alt_rounded),
                            label: const Text('Reset everything'),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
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

class _Row extends StatelessWidget {
  const _Row({required this.icon, required this.title, required this.value, this.onTap, this.trailing, this.attention = false});

  final IconData icon;
  final String title;
  final String value;
  final VoidCallback? onTap;
  final Widget? trailing;
  final bool attention;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: Space.md, vertical: 12),
        child: Row(
          children: [
            Icon(icon, size: 20, color: p.accent),
            const SizedBox(width: Space.md),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title, style: const TextStyle(fontWeight: FontWeight.w600)),
                  const SizedBox(height: 2),
                  Text(
                    value,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: SlashTheme.mono(size: 11.5, color: attention ? p.warning : p.textFaint),
                  ),
                ],
              ),
            ),
            trailing ?? Icon(Icons.chevron_right_rounded, color: p.textFaint),
          ],
        ),
      ),
    );
  }
}
