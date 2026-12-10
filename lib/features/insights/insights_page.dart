import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:printing/printing.dart';

import '../../ai/ai_settings.dart';
import '../../ai/llm.dart';
import '../../app/routes.dart';
import '../../core/util/format.dart';
import '../../design/design.dart';
import '../../github/github_state.dart';
import '../shell/page_scaffold.dart';
import '../shell/workspace_picker.dart';
import 'insights_state.dart';
import 'insights_widgets.dart';
import 'pulse.dart';
import 'pulse_pdf.dart';

/// "Repo pulse": activity, CI health and an AI digest for the workspace repo.
class InsightsPage extends ConsumerStatefulWidget {
  const InsightsPage({super.key});

  @override
  ConsumerState<InsightsPage> createState() => _InsightsPageState();
}

class _InsightsPageState extends ConsumerState<InsightsPage> {
  bool _digesting = false;
  bool _exporting = false;
  String? _digestError;

  Future<void> _digest(PulseKey key, PulseData data, PulseStats stats) async {
    final llm = ref.read(llmProvider);
    if (llm == null) {
      showToast(
        context,
        'Add an AI provider in Settings to generate a digest.',
        tone: Tone.warning,
        actionLabel: 'Settings',
        onAction: () => context.push(Routes.settings),
      );
      return;
    }
    setState(() {
      _digesting = true;
      _digestError = null;
    });
    try {
      final answer = await llm.ask(
        '${pulseDigestInstructions(data)}\nData:\n${pulseDigestPrompt(data, stats)}',
        system: pulseDigestSystem,
        maxTokens: 2000,
      );
      ref.read(digestCacheProvider.notifier).put(key, answer.trim());
    } on Object catch (e) {
      if (mounted) setState(() => _digestError = '$e');
    } finally {
      if (mounted) setState(() => _digesting = false);
    }
  }

  Future<void> _export(PulseKey key, PulseData data, PulseStats stats) async {
    setState(() => _exporting = true);
    try {
      final bytes = await buildPulsePdf(data, stats, digest: ref.read(digestCacheProvider)[key]?.markdown);
      await Printing.sharePdf(
        bytes: bytes,
        filename: 'slash-pulse-${data.repo.owner}-${data.repo.name}-${data.window.label}.pdf',
      );
    } on Object catch (e) {
      if (mounted) showToast(context, 'Couldn’t export PDF: $e', tone: Tone.danger);
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final gh = ref.watch(githubProvider);
    final ws = ref.watch(workspaceProvider);

    if (gh == null) {
      return PageScaffold(
        title: 'Insights',
        body: EmptyState(
          icon: Icons.link_rounded,
          title: 'Connect GitHub',
          message: 'Sign in to see the pulse of your repositories.',
          action: FilledButton(onPressed: () => context.push(Routes.settings), child: const Text('Open settings')),
        ),
      );
    }
    if (ws == null) {
      return PageScaffold(
        title: 'Insights',
        body: EmptyState(
          icon: Icons.insights_rounded,
          title: 'Pick a workspace',
          message: 'Choose a repository to see commits, PRs, issues and CI health over time.',
          action: FilledButton(onPressed: () => showWorkspacePicker(context), child: const Text('Choose repository')),
        ),
      );
    }

    final window = ref.watch(pulseWindowProvider);
    final key = (repo: ws.ref, window: window);
    final pulse = ref.watch(pulseProvider(key));
    final stats = ref.watch(pulseStatsProvider(key));
    final data = pulse.value;
    final loading = pulse.isLoading;

    final windowPicker = SegmentedButton<PulseWindow>(
      showSelectedIcon: false,
      style: const ButtonStyle(visualDensity: VisualDensity.compact),
      segments: [for (final w in PulseWindow.values) ButtonSegment(value: w, label: Text(w.label))],
      selected: {window},
      onSelectionChanged: (s) => ref.read(pulseWindowProvider.notifier).set(s.first),
    );

    return PageScaffold(
      title: 'Insights',
      subtitle: '${ws.ref.fullName} · ${window.description}',
      actions: [
        if (loading && data != null)
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: 12),
            child: SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2)),
          )
        else
          IconButton(
            tooltip: 'Refresh',
            onPressed: () => ref.invalidate(pulseProvider(key)),
            icon: const Icon(Icons.refresh_rounded),
          ),
        IconButton(
          tooltip: 'Export PDF',
          onPressed: data == null || stats == null || _exporting ? null : () => _export(key, data, stats),
          icon: _exporting
              ? const SizedBox.square(dimension: 18, child: CircularProgressIndicator(strokeWidth: 2))
              : const Icon(Icons.picture_as_pdf_outlined),
        ),
      ],
      body: AsyncView(
        value: pulse,
        onRetry: () => ref.invalidate(pulseProvider(key)),
        loading: _Frame(children: [Align(alignment: Alignment.centerLeft, child: windowPicker), const SizedBox(height: Space.md), const SkeletonList(count: 5, height: 90)]),
        data: (data) {
          final s = stats ?? PulseStats.from(data);
          return RefreshIndicator(
            onRefresh: () => ref.refresh(pulseProvider(key).future),
            child: _Frame(
              children: [
                Row(
                  children: [
                    Expanded(child: Align(alignment: Alignment.centerLeft, child: windowPicker)),
                    Text('updated ${timeAgo(data.generatedAt)}', style: TextStyle(fontSize: 12, color: context.palette.textFaint)),
                  ],
                ),
                if (data.errors.isNotEmpty) ...[const SizedBox(height: Space.md), _Partial(errors: data.errors)],
                const SizedBox(height: Space.md),
                _Kpis(data: data, stats: s),
                const SizedBox(height: Space.md),
                _DigestPanel(
                  digest: ref.watch(digestCacheProvider)[key],
                  busy: _digesting,
                  error: _digestError,
                  hasLlm: ref.watch(llmProvider) != null,
                  onGenerate: () => _digest(key, data, s),
                ),
                const SizedBox(height: Space.md),
                CommitsChart(buckets: s.commitBuckets, starts: s.bucketStarts, hourly: data.window.hourly),
                _TwoUp(
                  left: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SectionHeader('Top contributors', trailing: Text('${s.contributors.length}', style: TextStyle(fontSize: 12, color: context.palette.textFaint))),
                      ContributorsPanel(contributors: s.contributors),
                    ],
                  ),
                  right: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      const SectionHeader('Notable events'),
                      TimelinePanel(events: s.timeline),
                    ],
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

class _Frame extends StatelessWidget {
  const _Frame({required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final h = context.isCompact ? Space.md : Space.xl;
    return Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 1000),
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: EdgeInsets.fromLTRB(h, Space.sm, h, Space.xxl),
          children: children,
        ),
      ),
    );
  }
}

/// Side by side when wide, stacked on phones.
class _TwoUp extends StatelessWidget {
  const _TwoUp({required this.left, required this.right});

  final Widget left;
  final Widget right;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, box) => box.maxWidth < 720
          ? Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [left, right])
          : Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(child: left),
                const SizedBox(width: Space.md),
                Expanded(child: right),
              ],
            ),
    );
  }
}

class _Partial extends StatelessWidget {
  const _Partial({required this.errors});

  final Map<String, String> errors;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Panel(
      padding: const EdgeInsets.all(Space.md),
      color: p.warning.withValues(alpha: 0.06),
      borderColor: p.warning.withValues(alpha: 0.35),
      child: Row(
        children: [
          Icon(Icons.warning_amber_rounded, size: 18, color: p.warning),
          const SizedBox(width: Space.sm),
          Expanded(
            child: Tooltip(
              message: errors.entries.map((e) => '${e.key}: ${e.value}').join('\n'),
              child: Text(
                'Partial data — couldn’t load ${errors.keys.join(', ')}.',
                style: TextStyle(fontSize: 12.5, color: p.text),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _Kpis extends StatelessWidget {
  const _Kpis({required this.data, required this.stats});

  final PulseData data;
  final PulseStats stats;

  @override
  Widget build(BuildContext context) {
    String n(List<Object> l) => data.capped(l) ? '${l.length}+' : compactNumber(l.length);
    bool err(String k) => data.errors.containsKey(k);
    final rate = stats.ciSuccessRate;
    final openPrs = data.prsOpened.where((p) => p.open).length;
    return TileGrid(
      children: [
        KpiTile(
          label: 'Commits',
          value: n(data.commits),
          icon: Icons.commit_rounded,
          detail: '${stats.contributors.length} author${stats.contributors.length == 1 ? '' : 's'}',
          unavailable: err('commits'),
        ),
        KpiTile(
          label: 'PRs merged',
          value: n(data.prsMerged),
          icon: Icons.merge_rounded,
          tone: Tone.success,
          detail: err('pull requests') ? null : '${n(data.prsOpened)} opened · $openPrs still open',
          unavailable: err('merged pull requests'),
        ),
        KpiTile(
          label: 'Issues opened',
          value: n(data.issuesOpened),
          icon: Icons.adjust_rounded,
          tone: Tone.info,
          detail: 'new in window',
          unavailable: err('issues'),
        ),
        KpiTile(
          label: 'Issues closed',
          value: n(data.issuesClosed),
          icon: Icons.task_alt_rounded,
          tone: Tone.success,
          detail: err('issues')
              ? null
              : data.issuesClosed.length >= data.issuesOpened.length
              ? 'keeping up'
              : 'backlog growing',
          unavailable: err('closed issues'),
        ),
        KpiTile(
          label: 'CI success',
          value: rate == null ? '—' : '${(rate * 100).round()}%',
          icon: Icons.play_circle_outline_rounded,
          tone: rate == null ? Tone.neutral : rate >= 0.9 ? Tone.success : rate >= 0.7 ? Tone.warning : Tone.danger,
          detail: '${stats.ciFailed} failed of ${data.runs.length} runs',
          unavailable: err('workflow runs'),
        ),
      ],
    );
  }
}

class _DigestPanel extends StatelessWidget {
  const _DigestPanel({required this.digest, required this.busy, required this.error, required this.hasLlm, required this.onGenerate});

  final ({String markdown, DateTime at})? digest;
  final bool busy;
  final String? error;
  final bool hasLlm;
  final VoidCallback onGenerate;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final d = digest;
    final icon = busy
        ? const SizedBox.square(dimension: 14, child: CircularProgressIndicator(strokeWidth: 2))
        : Icon(d == null ? Icons.auto_awesome_rounded : Icons.refresh_rounded, size: 16);
    final label = Text(busy ? 'Thinking…' : d == null ? 'Generate' : 'Regenerate');
    return Panel(
      borderColor: p.accent.withValues(alpha: 0.4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(Icons.auto_awesome_rounded, size: 18, color: p.accent),
              const SizedBox(width: Space.sm),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('Engineering pulse', style: TextStyle(fontWeight: FontWeight.w700)),
                    Text(
                      d != null
                          ? 'AI digest · ${timeAgo(d.at)}'
                          : hasLlm
                          ? 'Highlights, risks and next actions from this window.'
                          : 'Connect an AI provider in Settings for a digest.',
                      style: TextStyle(fontSize: 12, color: p.textMuted),
                    ),
                  ],
                ),
              ),
              if (d != null)
                IconButton(
                  tooltip: 'Copy',
                  visualDensity: VisualDensity.compact,
                  onPressed: () => copyToClipboard(context, d.markdown, label: 'Digest copied'),
                  icon: const Icon(Icons.copy_rounded, size: 16),
                ),
              const SizedBox(width: Space.xs),
              if (d == null)
                FilledButton.icon(onPressed: busy ? null : onGenerate, icon: icon, label: label)
              else
                OutlinedButton.icon(onPressed: busy ? null : onGenerate, icon: icon, label: label),
            ],
          ),
          if (error != null) ...[
            const SizedBox(height: Space.sm),
            Text(error!, style: TextStyle(color: p.danger, fontSize: 12.5)),
          ],
          if (d != null) ...[
            const SizedBox(height: Space.md),
            Divider(height: 1, color: p.border),
            const SizedBox(height: Space.sm),
            MarkdownView(d.markdown, compact: true),
          ],
        ],
      ),
    );
  }
}
