import 'package:flutter/material.dart';
import 'package:flutter_animate/flutter_animate.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../ai/ai_settings.dart';
import '../../app/routes.dart';
import '../../core/storage/prefs.dart';
import '../../design/design.dart';
import '../../github/github_state.dart';
import '../settings/connect_widgets.dart';

/// First run: what Slash is, then connect a model and GitHub. Both optional.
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

  void _next() => _step == 2 ? _finish() : setState(() => _step++);

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final aiReady = ref.watch(aiSettingsProvider).value?.isReady ?? false;
    final ghReady = ref.watch(githubSessionProvider).value != null;

    final steps = [
      _Welcome(onStart: _next),
      _Step(
        title: 'Connect a model',
        subtitle: 'Slash works with Claude, GPT, Gemini, OpenRouter, Ollama or any OpenAI-compatible server. Keys stay in your keychain.',
        done: aiReady,
        child: ProviderEditor(compact: true, onSaved: _next),
      ),
      _Step(
        title: 'Connect GitHub',
        subtitle: 'Browse code, review pull requests, triage issues, watch Actions and ship commits.',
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
                              for (var i = 1; i < 3; i++)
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
                        TextButton(onPressed: _next, child: Text(_step == 2 ? 'Finish' : 'Skip')),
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
      (Icons.auto_awesome_rounded, 'Agents that ship', 'Describe a change; the agent reads your repo, stages edits and opens the PR.'),
      (Icons.rate_review_outlined, 'AI code review', 'Line-level findings on any pull request, posted as a real review.'),
      (Icons.monitor_heart_outlined, 'CI diagnosis', 'Failed run? Get the root cause and a fix from the logs.'),
      (Icons.dns_outlined, 'Servers in your pocket', 'Live health, containers, logs, a real terminal and runbooks over SSH.'),
    ];
    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SizedBox(height: Space.xxl),
          Container(
            width: 56,
            height: 56,
            alignment: Alignment.center,
            decoration: BoxDecoration(color: p.accent, borderRadius: const BorderRadius.all(Radii.lg)),
            child: Text('/', style: TextStyle(color: p.onAccent, fontSize: 30, fontWeight: FontWeight.w900)),
          ).animate().scale(begin: const Offset(0.6, 0.6), duration: 420.ms, curve: Curves.easeOutBack),
          const SizedBox(height: Space.lg),
          Text('Slash', style: context.text.displaySmall?.copyWith(fontWeight: FontWeight.w800)),
          const SizedBox(height: Space.xs),
          Text(
            'An AI command center for your code and your servers.',
            style: context.text.titleMedium?.copyWith(color: p.textMuted),
          ),
          const SizedBox(height: Space.xl),
          for (final (i, (icon, title, body)) in features.indexed)
            Padding(
              padding: const EdgeInsets.only(bottom: Space.md),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(color: p.accentSoft, borderRadius: const BorderRadius.all(Radii.md)),
                    child: Icon(icon, size: 20, color: p.accent),
                  ),
                  const SizedBox(width: Space.md),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(title, style: const TextStyle(fontWeight: FontWeight.w600)),
                        const SizedBox(height: 2),
                        Text(body, style: TextStyle(color: p.textMuted, height: 1.4)),
                      ],
                    ),
                  ),
                ],
              ),
            ).animate().fadeIn(delay: (120 + 70 * i).ms, duration: 300.ms).slideX(begin: 0.04, end: 0),
          const SizedBox(height: Space.xl),
          SizedBox(
            width: double.infinity,
            child: FilledButton(onPressed: onStart, child: const Text('Get started')),
          ),
          const SizedBox(height: Space.sm),
          Center(
            child: Text.rich(
              TextSpan(children: [
                const TextSpan(text: 'Press '),
                WidgetSpan(alignment: PlaceholderAlignment.middle, child: Kbd('⌘K')),
                const TextSpan(text: ' anywhere for the command palette.'),
              ]),
              style: TextStyle(color: p.textFaint, fontSize: 12.5),
            ),
          ),
        ],
      ),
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
