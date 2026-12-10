import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../ai/ai_settings.dart';
import '../../ai/llm.dart';
import '../../app/routes.dart';
import '../../design/design.dart';
import '../../github/github_state.dart';
import '../../github/models.dart';
import 'issues_state.dart';

/// Opens the new-issue composer. Returns the created issue, if any.
Future<Issue?> showNewIssueSheet(BuildContext context, RepoRef repo) {
  return showModalBottomSheet<Issue>(
    context: context,
    useRootNavigator: true,
    isScrollControlled: true,
    useSafeArea: true,
    constraints: const BoxConstraints(maxWidth: 680),
    builder: (_) => _NewIssueSheet(repo: repo),
  );
}

class _NewIssueSheet extends ConsumerStatefulWidget {
  const _NewIssueSheet({required this.repo});

  final RepoRef repo;

  @override
  ConsumerState<_NewIssueSheet> createState() => _NewIssueSheetState();
}

class _NewIssueSheetState extends ConsumerState<_NewIssueSheet> {
  final _title = TextEditingController();
  final _body = TextEditingController();
  final _notes = TextEditingController();
  bool _showDraft = false;
  bool _drafting = false;
  bool _creating = false;

  @override
  void initState() {
    super.initState();
    _title.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _title.dispose();
    _body.dispose();
    _notes.dispose();
    super.dispose();
  }

  void _toggleDraft() {
    if (ref.read(llmProvider) == null) {
      showToast(
        context,
        'Add an AI provider in Settings to draft issues with AI.',
        tone: Tone.warning,
        actionLabel: 'Settings',
        onAction: () => context.push(Routes.settings),
      );
      return;
    }
    setState(() => _showDraft = !_showDraft);
  }

  Future<void> _draft() async {
    final llm = ref.read(llmProvider);
    final notes = _notes.text.trim();
    if (llm == null || notes.isEmpty) return;
    setState(() => _drafting = true);
    try {
      final reply = await llm.ask(
        buildIssueDraftPrompt(notes, widget.repo),
        system: issueDraftSystem,
        maxTokens: 3000,
      );
      final draft = parseIssueDraft(reply);
      if (!mounted) return;
      _title.text = draft.title;
      _body.text = draft.body;
      setState(() => _showDraft = false);
      showToast(context, 'Draft ready — review and edit before creating.', tone: Tone.success);
    } catch (e) {
      if (mounted) showToast(context, 'Couldn\'t draft the issue: $e', tone: Tone.danger);
    } finally {
      if (mounted) setState(() => _drafting = false);
    }
  }

  Future<void> _create() async {
    final gh = ref.read(githubProvider);
    final title = _title.text.trim();
    if (gh == null || title.isEmpty) return;
    setState(() => _creating = true);
    try {
      final issue = await gh.createIssue(widget.repo, title: title, body: _body.text.trim());
      if (mounted) Navigator.pop(context, issue);
    } catch (e) {
      if (mounted) {
        showToast(context, 'Couldn\'t create the issue: $e', tone: Tone.danger);
        setState(() => _creating = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(Space.xl),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('New issue', style: context.text.titleMedium),
                      const SizedBox(height: 2),
                      Text(widget.repo.fullName, style: TextStyle(color: p.textMuted, fontSize: 12.5)),
                    ],
                  ),
                ),
                TextButton.icon(
                  onPressed: _drafting ? null : _toggleDraft,
                  icon: const Icon(Icons.auto_awesome_rounded, size: 16),
                  label: const Text('Draft with AI'),
                ),
              ],
            ),
            AnimatedSize(
              duration: Motion.medium,
              curve: Motion.curve,
              alignment: Alignment.topCenter,
              child: !_showDraft
                  ? const SizedBox(width: double.infinity)
                  : Padding(
                      padding: const EdgeInsets.only(top: Space.md),
                      child: Panel(
                        color: p.accentSoft,
                        borderColor: p.accent.withValues(alpha: 0.35),
                        padding: const EdgeInsets.all(Space.md),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Text(
                              'Jot down what\'s wrong or what you want — the AI writes a structured issue you can edit.',
                              style: TextStyle(fontSize: 12.5, color: p.textMuted, height: 1.4),
                            ),
                            const SizedBox(height: Space.sm),
                            TextField(
                              controller: _notes,
                              autofocus: true,
                              minLines: 3,
                              maxLines: 8,
                              decoration: const InputDecoration(
                                hintText: 'e.g. login button does nothing on android after update, works on web',
                              ),
                            ),
                            const SizedBox(height: Space.sm),
                            Align(
                              alignment: Alignment.centerRight,
                              child: FilledButton.icon(
                                onPressed: _drafting ? null : _draft,
                                icon: _drafting
                                    ? const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2))
                                    : const Icon(Icons.auto_awesome_rounded, size: 18),
                                label: Text(_drafting ? 'Drafting…' : 'Draft issue'),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
            ),
            const SizedBox(height: Space.lg),
            TextField(
              controller: _title,
              autofocus: !_showDraft,
              textInputAction: TextInputAction.next,
              decoration: const InputDecoration(labelText: 'Title'),
            ),
            const SizedBox(height: Space.md),
            TextField(
              controller: _body,
              minLines: 6,
              maxLines: 16,
              decoration: const InputDecoration(
                labelText: 'Description',
                hintText: 'Markdown supported',
                alignLabelWithHint: true,
              ),
            ),
            const SizedBox(height: Space.lg),
            FilledButton.icon(
              onPressed: _creating || _title.text.trim().isEmpty ? null : _create,
              icon: _creating
                  ? const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.add_rounded, size: 18),
              label: const Text('Create issue'),
            ),
          ],
        ),
      ),
    );
  }
}
