import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../ai/agent/prompts.dart';
import '../../ai/ai_settings.dart';
import '../../app/routes.dart';
import '../../core/util/format.dart';
import '../../design/design.dart';
import '../../github/github_state.dart';
import '../../github/models.dart';
import '../agent/agent_state.dart';
import 'actions_state.dart';

/// "Diagnose with AI" + "Fix with agent" for a failed run.
class DiagnosisPanel extends ConsumerStatefulWidget {
  const DiagnosisPanel({super.key, required this.repo, required this.run, required this.jobs, this.autoStart = false});

  final RepoRef repo;
  final WorkflowRun run;

  /// Jobs of the run, when loaded.
  final List<Job>? jobs;

  /// Start diagnosing as soon as the panel appears, unless already cached.
  final bool autoStart;

  @override
  ConsumerState<DiagnosisPanel> createState() => _DiagnosisPanelState();
}

class _DiagnosisPanelState extends ConsumerState<DiagnosisPanel> {
  bool _busy = false;
  String? _error;

  RunKey get _key => (repo: widget.repo, runId: widget.run.id);

  @override
  void initState() {
    super.initState();
    if (widget.autoStart) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && ref.read(diagnosisCacheProvider)[_key] == null) _diagnose();
      });
    }
  }

  void _needsLlm() {
    showToast(
      context,
      'Add an AI provider in Settings first.',
      tone: Tone.warning,
      actionLabel: 'Settings',
      onAction: () => context.push(Routes.settings),
    );
  }

  Future<void> _diagnose() async {
    final llm = ref.read(llmProvider);
    final gh = ref.read(githubProvider);
    if (llm == null) {
      _needsLlm();
      return;
    }
    if (gh == null) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final List<Job> jobs = widget.jobs ?? await ref.read(jobsProvider(_key).future);
      final d = await diagnoseRun(gh: gh, llm: llm, repo: widget.repo, run: widget.run, jobs: jobs);
      ref.read(diagnosisCacheProvider.notifier).put(_key, d);
    } on Object catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _fixWithAgent() {
    if (ref.read(llmProvider) == null) {
      _needsLlm();
      return;
    }
    final r = widget.run;
    final id = startAgent(
      ref,
      mode: AgentMode.build,
      prompt:
          'CI run ${r.id} (${r.name}) failed on branch ${r.branch} in ${widget.repo.fullName}. '
          'Use get_ci_failure_logs with run_id ${r.id}, find the root cause in the code, and stage a fix.',
      title: 'Fix CI #${r.runNumber}',
    );
    context.go(Routes.agentSession(id));
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final d = ref.watch(diagnosisCacheProvider)[_key];
    final hasLlm = ref.watch(llmProvider) != null;

    return Panel(
      padding: const EdgeInsets.all(Space.lg),
      borderColor: p.accent.withValues(alpha: 0.45),
      color: Color.alphaBlend(p.accentSoft.withValues(alpha: 0.06), p.surface),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(7),
                decoration: BoxDecoration(color: p.accentSoft, borderRadius: const BorderRadius.all(Radii.sm)),
                child: Icon(Icons.auto_awesome_rounded, size: 18, color: p.accent),
              ),
              const SizedBox(width: Space.md),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Why did this fail?', style: context.text.titleSmall?.copyWith(fontWeight: FontWeight.w700)),
                    Text(
                      hasLlm
                          ? 'AI reads the failed job logs and finds the root cause.'
                          : 'Connect an AI provider in Settings to diagnose failures.',
                      style: TextStyle(fontSize: 12.5, color: p.textMuted),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: Space.md),
          Wrap(
            spacing: Space.sm,
            runSpacing: Space.sm,
            children: [
              FilledButton.icon(
                onPressed: _busy ? null : _diagnose,
                icon: _busy
                    ? const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2))
                    : Icon(d == null ? Icons.auto_awesome_rounded : Icons.refresh_rounded, size: 18),
                label: Text(_busy ? 'Reading logs…' : d == null ? 'Diagnose with AI' : 'Diagnose again'),
              ),
              OutlinedButton.icon(
                onPressed: _fixWithAgent,
                icon: const Icon(Icons.build_circle_outlined, size: 18),
                label: const Text('Fix with agent'),
              ),
            ],
          ),
          if (_error != null) ...[
            const SizedBox(height: Space.md),
            Text(_error!, style: TextStyle(color: p.danger, fontSize: 13)),
          ],
          if (d != null) ...[
            const SizedBox(height: Space.lg),
            Divider(height: 1, color: p.border),
            const SizedBox(height: Space.md),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Pill('${d.jobs.length} job${d.jobs.length == 1 ? '' : 's'} analysed', icon: Icons.fact_check_outlined),
                Pill('${compactNumber(d.chars)} chars of log'),
                if (d.truncated)
                  const Tooltip(
                    message: 'Logs were too long; only the tail and the regions around error lines were sent.',
                    child: Pill('truncated', tone: Tone.warning, icon: Icons.content_cut_rounded),
                  ),
                if (d.skipped.isNotEmpty)
                  Pill('${d.skipped.length} log${d.skipped.length == 1 ? '' : 's'} unavailable', tone: Tone.warning),
                Text(timeAgo(d.at), style: TextStyle(fontSize: 12, color: p.textFaint)),
                IconButton(
                  tooltip: 'Copy diagnosis',
                  visualDensity: VisualDensity.compact,
                  onPressed: () => copyToClipboard(context, d.markdown, label: 'Diagnosis copied'),
                  icon: const Icon(Icons.copy_rounded, size: 16),
                ),
              ],
            ),
            const SizedBox(height: Space.sm),
            MarkdownView(d.markdown, compact: true),
          ],
        ],
      ),
    );
  }
}
