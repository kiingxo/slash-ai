import 'dart:async';

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../ai/agent/changeset.dart';
import '../../ai/ai_settings.dart';
import '../../ai/llm.dart';
import '../../app/routes.dart';
import '../../design/design.dart';
import '../../github/github_state.dart';
import '../../github/models.dart';
import '../shell/page_scaffold.dart';
import 'changes_state.dart';

/// Lowercase, dash-separated branch-safe slug.
String slugify(String text, {int max = 40}) {
  final slug = text
      .toLowerCase()
      .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
      .replaceAll(RegExp(r'^-+|-+$'), '');
  final cut = slug.length > max ? slug.substring(0, max) : slug;
  return cut.replaceAll(RegExp(r'-+$'), '');
}

/// Parses the JSON object in a model reply, tolerating code fences and prose.
Map<String, Object?>? extractJsonObject(String reply) {
  final start = reply.indexOf('{');
  final end = reply.lastIndexOf('}');
  if (start < 0 || end <= start) return null;
  try {
    final value = jsonDecode(reply.substring(start, end + 1));
    return value is Map<String, Object?> ? value : null;
  } on FormatException {
    return null;
  }
}

/// Review staged changes and ship them as one commit, optionally as a PR.
class ChangesPage extends ConsumerStatefulWidget {
  const ChangesPage({super.key});

  @override
  ConsumerState<ChangesPage> createState() => _ChangesPageState();
}

class _ChangesPageState extends ConsumerState<ChangesPage> {
  final _branch = TextEditingController();
  final _message = TextEditingController();
  final _title = TextEditingController();
  final _body = TextEditingController();
  final _expanded = <String>{};

  bool _newBranch = true;
  bool _openPr = true;
  bool _draft = false;
  bool _drafting = false;
  bool _shipping = false;
  _Shipped? _shipped;

  @override
  void initState() {
    super.initState();
    // Pick up edits made in the on-device checkout since the last visit.
    unawaited(ref.read(changesProvider.notifier).syncFromWorkspace());
    final ws = ref.read(workspaceProvider);
    _newBranch = ws == null || ws.branch == ws.repo.defaultBranch;
    _openPr = _newBranch;
    _branch.text = 'slash/${DateTime.now().millisecondsSinceEpoch.toRadixString(36)}';
  }

  @override
  void dispose() {
    for (final c in [_branch, _message, _title, _body]) {
      c.dispose();
    }
    super.dispose();
  }

  String _patch(Changeset cs, {int budget = 60000}) {
    final buf = StringBuffer();
    for (final c in cs.changes) {
      final status = c.isNew ? 'added' : c.isDeleted ? 'deleted' : 'modified';
      buf.writeln('### ${c.path} ($status)');
      buf.writeln(c.diff.unified(path: c.path));
      if (buf.length > budget) {
        buf.writeln('… (diff truncated)');
        break;
      }
    }
    return buf.toString();
  }

  Future<void> _draftWithAi() async {
    final llm = ref.read(llmProvider);
    if (llm == null) {
      showToast(context, 'Add an AI provider in Settings to draft messages.', tone: Tone.warning);
      return;
    }
    setState(() => _drafting = true);
    try {
      final reply = await llm.ask(
        'Write commit and pull request metadata for this change.\n\n'
        'Reply with only a JSON object: {"branch": "short-kebab-slug", "message": "conventional commit subject (max 72 chars), blank line, short body", '
        '"title": "PR title", "body": "Markdown PR description: summary, notable changes as bullets, how to test"}.\n\n'
        '${_patch(ref.read(changesetProvider))}',
        system: 'You write precise, plain git metadata. No emoji. No marketing tone. Never mention AI or who wrote the change.',
        maxTokens: 4000,
      );
      final json = extractJsonObject(reply);
      if (json == null) throw const FormatException('The model did not return JSON.');
      setState(() {
        final slug = slugify('${json['branch'] ?? json['title'] ?? ''}');
        if (slug.isNotEmpty) _branch.text = 'slash/$slug';
        _message.text = '${json['message'] ?? ''}'.trim();
        _title.text = '${json['title'] ?? ''}'.trim();
        _body.text = '${json['body'] ?? ''}'.trim();
      });
    } on Object catch (e) {
      if (mounted) showToast(context, 'Could not draft: $e', tone: Tone.danger);
    } finally {
      if (mounted) setState(() => _drafting = false);
    }
  }

  Future<void> _ship() async {
    final gh = ref.read(githubProvider);
    final ws = ref.read(workspaceProvider);
    final cs = ref.read(changesetProvider);
    if (gh == null || ws == null || cs.isEmpty) return;

    final message = _message.text.trim();
    final target = _newBranch ? _branch.text.trim() : ws.branch;
    if (message.isEmpty) {
      showToast(context, 'Write a commit message first.', tone: Tone.warning);
      return;
    }
    if (target.isEmpty || target.contains(' ')) {
      showToast(context, 'Branch name is invalid.', tone: Tone.warning);
      return;
    }
    final pr = _openPr && target != ws.branch;
    final ok = await confirm(
      context,
      title: pr ? 'Commit and open pull request?' : 'Commit to $target?',
      message: '${cs.length} file${cs.length == 1 ? '' : 's'} will be committed to ${ws.ref.fullName}@$target'
          '${pr ? ' and a ${_draft ? 'draft ' : ''}pull request opened into ${ws.branch}' : ''}.',
      confirmLabel: pr ? 'Ship' : 'Commit',
    );
    if (!ok || !mounted) return;

    setState(() => _shipping = true);
    try {
      final sha = await gh.commitChanges(
        ws.ref,
        branch: target,
        changes: cs.toCommit(),
        message: message,
        baseBranch: ws.branch,
      );
      String? url;
      int? number;
      if (pr) {
        final title = _title.text.trim().isEmpty ? message.split('\n').first : _title.text.trim();
        final opened = await gh.openPull(ws.ref, title: title, head: target, base: ws.branch, body: _body.text.trim(), draft: _draft);
        url = opened.htmlUrl;
        number = opened.number;
      }
      final files = cs.length;
      await ref.read(changesProvider.notifier).markShipped();
      ref.invalidate(treeProvider);
      ref.invalidate(branchesProvider);
      setState(() => _shipped = _Shipped(sha: sha, branch: target, files: files, prUrl: url, prNumber: number, repo: ws.ref));
    } on Object catch (e) {
      if (mounted) showToast(context, 'Ship failed: $e', tone: Tone.danger);
    } finally {
      if (mounted) setState(() => _shipping = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(changesProvider);
    final ws = ref.watch(workspaceProvider);
    final cs = ref.watch(changesetProvider);
    final changes = cs.changes;

    if (_shipped != null) {
      return PageScaffold(title: 'Shipped', showBack: true, body: _ShippedView(shipped: _shipped!));
    }

    return PageScaffold(
      title: 'Ship changes',
      subtitle: ws == null ? null : '${ws.ref.fullName} · ${ws.branch}',
      showBack: true,
      actions: [
        if (changes.isNotEmpty)
          IconButton(
            tooltip: 'Discard all',
            icon: const Icon(Icons.delete_sweep_outlined),
            onPressed: () async {
              final ok = await confirm(context, title: 'Discard all staged changes?', message: 'This cannot be undone.', destructive: true, confirmLabel: 'Discard');
              if (ok) await ref.read(changesProvider.notifier).clear();
            },
          ),
      ],
      body: changes.isEmpty
          ? EmptyState(
              icon: Icons.layers_clear_outlined,
              title: 'Nothing staged',
              message: 'Edits from the agent, the workspace and the editor land here for review before anything reaches GitHub.',
              action: FilledButton.icon(
                onPressed: () => context.go(Routes.agent),
                icon: const Icon(Icons.auto_awesome_rounded),
                label: const Text('Start a build'),
              ),
            )
          : LayoutBuilder(
              builder: (context, box) {
                final files = _FileList(
                  changes: changes,
                  expanded: _expanded,
                  onToggle: (p) => setState(() => _expanded.contains(p) ? _expanded.remove(p) : _expanded.add(p)),
                  onRevert: (p) => ref.read(changesProvider.notifier).revert(p),
                  additions: cs.additions,
                  deletions: cs.deletions,
                );
                final form = _shipForm(ws);
                if (box.maxWidth >= Breakpoints.expanded) {
                  return Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(child: files),
                      SizedBox(width: 400, child: SingleChildScrollView(padding: const EdgeInsets.all(Space.lg), child: form)),
                    ],
                  );
                }
                final p = context.palette;
                return ListView(
                  padding: const EdgeInsets.fromLTRB(Space.lg, Space.sm, Space.lg, Space.xxl),
                  children: [
                    Text('/ STAGED · ${ws?.ref.name ?? ''}', style: SlashTheme.label(p, color: p.accent)),
                    const SizedBox(height: 6),
                    Text.rich(
                      TextSpan(children: [
                        TextSpan(text: '${changes.length} '),
                        TextSpan(text: changes.length == 1 ? 'file' : 'files', style: TextStyle(color: p.textFaint)),
                      ]),
                      style: context.text.headlineMedium?.copyWith(fontSize: 34),
                    ),
                    const SizedBox(height: 4),
                    Text.rich(
                      TextSpan(children: [
                        TextSpan(text: '+${cs.additions}', style: TextStyle(color: p.success)),
                        const TextSpan(text: '  '),
                        TextSpan(text: '−${cs.deletions}', style: TextStyle(color: p.danger)),
                        TextSpan(text: '  ·  onto ${ws?.branch ?? 'base'}', style: TextStyle(color: p.textFaint)),
                      ]),
                      style: SlashTheme.mono(size: 12.5, color: p.textMuted),
                    ),
                    const SizedBox(height: Space.md),
                    _FileList(
                      changes: changes,
                      expanded: _expanded,
                      onToggle: (path) => setState(() => _expanded.contains(path) ? _expanded.remove(path) : _expanded.add(path)),
                      onRevert: (path) => ref.read(changesProvider.notifier).revert(path),
                      additions: cs.additions,
                      deletions: cs.deletions,
                      embedded: true,
                    ),
                    const SectionHeader('commit'),
                    form,
                  ],
                );
              },
            ),
    );
  }

  Widget _shipForm(Workspace? ws) {
    final p = context.palette;
    final canPr = _newBranch;
    return Padding(
      padding: EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(child: Text('Message', style: SlashTheme.label(p))),
              TextButton.icon(
                onPressed: _drafting ? null : _draftWithAi,
                icon: _drafting
                    ? const SizedBox.square(dimension: 14, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.auto_awesome_rounded, size: 16),
                label: const Text('Draft with AI'),
              ),
            ],
          ),
          const SizedBox(height: Space.sm),
          TextField(
            controller: _message,
            minLines: 2,
            maxLines: 6,
            decoration: const InputDecoration(labelText: 'Commit message', hintText: 'feat: describe the change'),
          ),
          const SizedBox(height: Space.md),
          SegmentedButton<bool>(
            segments: [
              const ButtonSegment(value: true, icon: Icon(Icons.call_split_rounded), label: Text('New branch')),
              ButtonSegment(value: false, icon: const Icon(Icons.commit_rounded), label: Text(ws?.branch ?? 'Current')),
            ],
            selected: {_newBranch},
            onSelectionChanged: (s) => setState(() {
              _newBranch = s.first;
              if (!_newBranch) _openPr = false;
            }),
          ),
          if (_newBranch) ...[
            const SizedBox(height: Space.sm),
            TextField(
              controller: _branch,
              style: SlashTheme.mono(size: 14),
              decoration: InputDecoration(labelText: 'Branch', prefixIcon: const Icon(Icons.alt_route_rounded, size: 18), helperText: 'From ${ws?.branch ?? 'base'}'),
            ),
          ],
          const SizedBox(height: Space.sm),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            value: _openPr && canPr,
            onChanged: canPr ? (v) => setState(() => _openPr = v) : null,
            title: const Text('Open a pull request'),
            subtitle: Text(canPr ? 'Into ${ws?.branch ?? 'base'}' : 'Needs a new branch', style: TextStyle(color: p.textMuted)),
          ),
          if (_openPr && canPr) ...[
            TextField(controller: _title, decoration: const InputDecoration(labelText: 'PR title', hintText: 'Defaults to the commit subject')),
            const SizedBox(height: Space.sm),
            TextField(controller: _body, minLines: 4, maxLines: 12, decoration: const InputDecoration(labelText: 'Description', alignLabelWithHint: true)),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              value: _draft,
              onChanged: (v) => setState(() => _draft = v ?? false),
              title: const Text('Draft'),
              controlAffinity: ListTileControlAffinity.leading,
            ),
          ],
          const SizedBox(height: Space.md),
          FilledButton.icon(
            onPressed: _shipping ? null : _ship,
            icon: _shipping
                ? const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.rocket_launch_rounded),
            label: Text(_openPr && canPr ? 'Commit & open PR' : 'Commit'),
          ),
        ],
      ),
    );
  }
}

class _FileList extends StatelessWidget {
  const _FileList({
    required this.changes,
    required this.expanded,
    required this.onToggle,
    required this.onRevert,
    required this.additions,
    required this.deletions,
    this.embedded = false,
  });

  /// Rendered inside another scroll view, without its own header.
  final bool embedded;
  final List<FileChange> changes;
  final Set<String> expanded;
  final ValueChanged<String> onToggle;
  final ValueChanged<String> onRevert;
  final int additions;
  final int deletions;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return ListView(
      shrinkWrap: embedded,
      physics: embedded ? const NeverScrollableScrollPhysics() : null,
      padding: embedded ? EdgeInsets.zero : const EdgeInsets.fromLTRB(Space.lg, Space.md, Space.lg, Space.xxl),
      children: [
        if (!embedded) ...[
          Row(
            children: [
              Text('${changes.length} file${changes.length == 1 ? '' : 's'}', style: context.text.titleMedium),
              const SizedBox(width: Space.sm),
              DiffStat(additions: additions, deletions: deletions),
            ],
          ),
          const SizedBox(height: Space.sm),
        ],
        for (final c in changes)
          Padding(
            padding: const EdgeInsets.only(bottom: Space.sm),
            child: Panel(
              padding: EdgeInsets.zero,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  InkWell(
                    onTap: () => onToggle(c.path),
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(Space.md, Space.sm, Space.xs, Space.sm),
                      child: Row(
                        children: [
                          Icon(expanded.contains(c.path) ? Icons.expand_more_rounded : Icons.chevron_right_rounded, size: 18, color: p.textMuted),
                          const SizedBox(width: Space.xs),
                          Pill(
                            c.isNew ? 'new' : c.isDeleted ? 'del' : 'mod',
                            tone: c.isNew ? Tone.success : c.isDeleted ? Tone.danger : Tone.accent,
                          ),
                          const SizedBox(width: Space.sm),
                          Expanded(
                            child: Text(c.path, overflow: TextOverflow.ellipsis, style: SlashTheme.mono(size: 13)),
                          ),
                          DiffStat(additions: c.diff.additions, deletions: c.diff.deletions),
                          IconButton(
                            tooltip: 'Revert file',
                            icon: const Icon(Icons.undo_rounded, size: 18),
                            onPressed: () => onRevert(c.path),
                          ),
                        ],
                      ),
                    ),
                  ),
                  if (expanded.contains(c.path))
                    Container(
                      decoration: BoxDecoration(border: Border(top: BorderSide(color: p.border))),
                      child: DiffView.compare(before: c.before ?? '', after: c.after ?? ''),
                    ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}

class _Shipped {
  const _Shipped({required this.sha, required this.branch, required this.files, required this.repo, this.prUrl, this.prNumber});

  final String sha;
  final String branch;
  final int files;
  final RepoRef repo;
  final String? prUrl;
  final int? prNumber;
}

class _ShippedView extends StatelessWidget {
  const _ShippedView({required this.shipped});

  final _Shipped shipped;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480),
        child: Padding(
          padding: const EdgeInsets.all(Space.xl),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.check_circle_rounded, size: 56, color: p.success),
              const SizedBox(height: Space.md),
              Text(shipped.prNumber != null ? 'Pull request #${shipped.prNumber} opened' : 'Committed', style: context.text.headlineSmall),
              const SizedBox(height: Space.sm),
              Text(
                '${shipped.files} file${shipped.files == 1 ? '' : 's'} on ${shipped.branch} · ${shipped.sha.length > 7 ? shipped.sha.substring(0, 7) : shipped.sha}',
                style: TextStyle(color: p.textMuted),
              ),
              const SizedBox(height: Space.xl),
              Wrap(
                spacing: Space.sm,
                runSpacing: Space.sm,
                alignment: WrapAlignment.center,
                children: [
                  if (shipped.prNumber != null)
                    FilledButton.icon(
                      onPressed: () => context.go(Routes.pull(shipped.repo, shipped.prNumber!)),
                      icon: const Icon(Icons.merge_type_rounded),
                      label: const Text('View pull request'),
                    ),
                  if (shipped.prUrl != null)
                    OutlinedButton.icon(
                      onPressed: () => launchUrl(Uri.parse(shipped.prUrl!)),
                      icon: const Icon(Icons.open_in_new_rounded),
                      label: const Text('Open on GitHub'),
                    ),
                  OutlinedButton(onPressed: () => context.go(Routes.home), child: const Text('Done')),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
