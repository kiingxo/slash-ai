import 'package:flutter/material.dart';
import 'package:flutter_animate/flutter_animate.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../ai/ai_settings.dart';
import '../../app/routes.dart';
import '../../core/storage/prefs.dart';
import '../../design/design.dart';
import '../../github/github_state.dart';
import '../../ops/ops_state.dart';
import '../ops/server_form.dart';
import '../settings/connect_widgets.dart';

/// First run: what Slash is, then a model, a first server and (optionally) GitHub.
class OnboardingPage extends ConsumerStatefulWidget {
  const OnboardingPage({super.key});

  @override
  ConsumerState<OnboardingPage> createState() => _OnboardingPageState();
}

class _OnboardingPageState extends ConsumerState<OnboardingPage> {
  int _step = 0;

  Future<void> _finish() async {
    await ref.read(prefsProvider).setFlag(PrefKeys.onboarded, true);
    if (mounted) context.go(Routes.home);
  }

  void _next() => _step == 3 ? _finish() : setState(() => _step++);

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final aiReady = ref.watch(aiSettingsProvider).value?.isReady ?? false;
    final ghReady = ref.watch(githubSessionProvider).value != null;
    final serversReady = ref.watch(serversProvider).isNotEmpty;

    final steps = [
      _Welcome(onStart: _next),
      _Step(
        title: 'Connect a model',
        subtitle: 'The brain behind investigations and fixes. Slash works with Claude, GPT, Gemini, OpenRouter, Ollama or any OpenAI-compatible server. Keys stay in your keychain.',
        done: aiReady,
        child: ProviderEditor(compact: true, onSaved: _next),
      ),
      _Step(
        title: 'Add your first server',
        subtitle: 'Slash connects over SSH. Nothing to install now; you can add the slashd daemon later from the server page.',
        done: serversReady,
        child: _ServerStep(onAdded: _next),
      ),
      _Step(
        title: 'Connect GitHub (optional)',
        subtitle: 'Link deploys to the commits behind them, diagnose failing CI, and let the agent ship fixes as pull requests.',
        done: ghReady,
        child: GitHubConnect(onConnected: _next),
      ),
    ];

    return Scaffold(
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: Padding(
              padding: const EdgeInsets.all(Space.lg),
              child: Column(
                children: [
                  if (_step > 0)
                    Row(
                      children: [
                        IconButton(onPressed: () => setState(() => _step--), icon: const Icon(Icons.arrow_back_rounded)),
                        Expanded(
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              for (var i = 1; i < 4; i++)
                                AnimatedContainer(
                                  duration: Motion.fast,
                                  margin: const EdgeInsets.symmetric(horizontal: 3),
                                  width: i == _step ? 22 : 8,
                                  height: 8,
                                  decoration: BoxDecoration(
                                    color: i <= _step ? p.accent : p.border,
                                    borderRadius: const BorderRadius.all(Radius.circular(4)),
                                  ),
                                ),
                            ],
                          ),
                        ),
                        TextButton(onPressed: _next, child: Text(_step == 3 ? 'Finish' : 'Skip')),
                      ],
                    ),
                  Expanded(
                    child: AnimatedSwitcher(
                      duration: Motion.medium,
                      child: KeyedSubtree(key: ValueKey(_step), child: steps[_step]),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _Welcome extends StatelessWidget {
  const _Welcome({required this.onStart});

  final VoidCallback onStart;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    const features = [
      ('01', 'Incidents arrive solved', 'When something breaks, an agent has already read the timeline, logs and metrics. You get the cause and a fix to approve.'),
      ('02', 'An agent inside your servers', 'It reads, searches, edits configs and runs commands over SSH. Every change is backed up and undoable in one tap.'),
      ('03', 'A native core on the box', 'slashd, a tiny Rust daemon: second-by-second metrics, what changed and when, log patterns, safe versioned edits.'),
      ('04', 'Alerts where you already are', 'Slack, Teams, Discord, Telegram, ntfy, PagerDuty or any webhook, with a watchdog that keeps watching while your phone sleeps.'),
    ];
    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SizedBox(height: Space.xl),
          const SlashMark(size: 44).animate().scale(begin: const Offset(0.6, 0.6), duration: 420.ms, curve: Curves.easeOutBack),
          const SizedBox(height: Space.xl),
          Text('/ ON-CALL, IN YOUR POCKET', style: SlashTheme.label(p, color: p.accent)),
          const SizedBox(height: Space.sm),
          Text.rich(
            TextSpan(children: [
              const TextSpan(text: 'Your servers break at 3am.\n'),
              TextSpan(text: 'Slash already knows why.', style: TextStyle(color: p.textMuted)),
            ]),
            style: const TextStyle(fontSize: 30, fontWeight: FontWeight.w600, letterSpacing: -0.6, height: 1.12),
          ).animate().fadeIn(duration: 380.ms).slideY(begin: 0.06, end: 0),
          const SizedBox(height: Space.lg),
          _IncidentPreview().animate().fadeIn(delay: 160.ms, duration: 360.ms),
          const SizedBox(height: Space.lg),
          for (final (i, (n, title, body)) in features.indexed)
            Container(
              padding: const EdgeInsets.symmetric(vertical: 12),
              decoration: BoxDecoration(border: Border(top: BorderSide(color: p.border))),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SizedBox(width: 34, child: Text(n, style: SlashTheme.mono(size: 12, color: p.accent, height: 1.5))),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(title, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 15)),
                        const SizedBox(height: 3),
                        Text(body, style: TextStyle(color: p.textMuted, height: 1.45, fontSize: 13.5)),
                      ],
                    ),
                  ),
                ],
              ),
            ).animate().fadeIn(delay: (260 + 70 * i).ms, duration: 300.ms),
          const SizedBox(height: Space.lg),
          SizedBox(
            width: double.infinity,
            height: 48,
            child: FilledButton(onPressed: onStart, child: const Text('Set up in 2 minutes')),
          ),
          const SizedBox(height: Space.sm),
          Center(
            child: Text(
              'Your keys and servers stay on this phone.',
              style: TextStyle(color: p.textFaint, fontSize: 12.5),
            ),
          ),
          const SizedBox(height: Space.lg),
        ],
      ),
    );
  }
}

/// A sample of what Slash shows when something breaks.
class _IncidentPreview extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    Widget line(String t, String text, Color c) => Padding(
      padding: const EdgeInsets.only(top: 3),
      child: Text.rich(
        TextSpan(children: [
          TextSpan(text: '$t  ', style: TextStyle(color: c)),
          TextSpan(text: text),
        ]),
        style: SlashTheme.mono(size: 11, color: p.textMuted),
      ),
    );
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: p.surface,
        border: Border.all(color: p.danger.withValues(alpha: 0.55)),
        borderRadius: const BorderRadius.all(Radii.lg),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Pill('critical', tone: Tone.danger, solid: true),
              const SizedBox(width: 8),
              Expanded(child: Text('api-1 · 5xx 38%', style: SlashTheme.mono(size: 11.5, color: p.textFaint))),
              StatusDot(tone: Tone.danger, pulse: true),
            ],
          ),
          const SizedBox(height: 8),
          const Text('/health returning 502', style: TextStyle(fontWeight: FontWeight.w600)),
          const SizedBox(height: 6),
          line('02:58', 'deploy a41c9e2 "move api to 8081"', p.accent),
          line('03:01', 'config /etc/nginx/sites-enabled/api', p.accent),
          line('03:02', 'connect() failed (111) ×1,284', p.danger),
          const SizedBox(height: 8),
          Text(
            'Likely cause: nginx still proxies to :8080 after the deploy moved the app to :8081.',
            style: TextStyle(fontSize: 13, height: 1.4, color: p.text),
          ),
        ],
      ),
    );
  }
}

class _ServerStep extends ConsumerWidget {
  const _ServerStep({required this.onAdded});

  final VoidCallback onAdded;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = context.palette;
    final servers = ref.watch(serversProvider);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final s in servers)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(
              children: [
                const StatusDot(),
                const SizedBox(width: 8),
                Text(s.name, style: const TextStyle(fontWeight: FontWeight.w600)),
                const SizedBox(width: 8),
                Expanded(child: Text('${s.username}@${s.host}', style: SlashTheme.mono(size: 11.5, color: p.textFaint))),
              ],
            ),
          ),
        FilledButton(
          onPressed: () async {
            final s = await showServerForm(context);
            if (s != null) onAdded();
          },
          child: Text(servers.isEmpty ? 'Add a server' : 'Add another'),
        ),
        const SizedBox(height: 10),
        Text(
          'Password or key. The host key is pinned on first connect, and secrets live in the keychain.',
          style: TextStyle(color: p.textFaint, fontSize: 12.5, height: 1.4),
        ),
      ],
    );
  }
}

class _Step extends StatelessWidget {
  const _Step({required this.title, required this.subtitle, required this.child, required this.done});

  final String title;
  final String subtitle;
  final Widget child;
  final bool done;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return SingleChildScrollView(
      padding: const EdgeInsets.only(top: Space.xl),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(child: Text(title, style: context.text.headlineSmall)),
              if (done) const Pill('Connected', tone: Tone.success, icon: Icons.check_rounded),
            ],
          ),
          const SizedBox(height: Space.xs),
          Text(subtitle, style: TextStyle(color: p.textMuted, height: 1.45)),
          const SizedBox(height: Space.lg),
          Panel(padding: const EdgeInsets.all(Space.lg), child: child),
        ],
      ),
    );
  }
}
