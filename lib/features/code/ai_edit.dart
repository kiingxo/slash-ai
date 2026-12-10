import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:re_editor/re_editor.dart';

import '../../ai/ai_settings.dart';
import '../../ai/llm.dart';
import '../../core/util/line_diff.dart';
import '../../design/design.dart';
import 'code_logic.dart';
import 'code_session.dart';

/// Opens the "Ask AI" sheet for [doc]'s selection (or the whole file).
///
/// [onOpenAgent] hands the instruction to a Build agent session instead.
Future<void> showAskAiSheet(
  BuildContext context, {
  required OpenDoc doc,
  required void Function(String instruction, LineRange? range) onOpenAgent,
}) {
  final controller = doc.controller;
  if (controller == null) return Future.value();
  final sel = controller.selection;
  final range = sel.isCollapsed
      ? null
      : LineRange(sel.start.index, sel.start.offset, sel.end.index, sel.end.offset);
  return showModalBottomSheet<void>(
    context: context,
    useRootNavigator: true,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    constraints: const BoxConstraints(maxWidth: 820),
    builder: (_) => _AskAiSheet(
      doc: doc,
      controller: controller,
      snapshot: controller.text,
      range: range,
      onOpenAgent: onOpenAgent,
    ),
  );
}

sealed class _Result {
  const _Result();
}

class _Answer extends _Result {
  const _Answer(this.markdown);
  final String markdown;
}

class _Edit extends _Result {
  const _Edit(this.replacement, this.after);

  /// Text replacing the target region.
  final String replacement;

  /// The whole file after applying [replacement].
  final String after;
}

class _AskAiSheet extends ConsumerStatefulWidget {
  const _AskAiSheet({
    required this.doc,
    required this.controller,
    required this.snapshot,
    required this.range,
    required this.onOpenAgent,
  });

  final OpenDoc doc;
  final CodeLineEditingController controller;
  final String snapshot;
  final LineRange? range;
  final void Function(String instruction, LineRange? range) onOpenAgent;

  @override
  ConsumerState<_AskAiSheet> createState() => _AskAiSheetState();
}

class _AskAiSheetState extends ConsumerState<_AskAiSheet> {
  final _input = TextEditingController();
  bool _busy = false;
  Object? _error;
  String? _raw;
  _Result? _result;
  int _request = 0;

  String get _target => widget.range == null ? 'whole file' : widget.range!.label;

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  Future<void> _run(String instruction, AiIntent intent) async {
    if (instruction.trim().isEmpty) return;
    final llm = ref.read(llmProvider);
    if (llm == null) {
      Navigator.pop(context);
      return;
    }
    final range = widget.range;
    final region = range == null ? widget.snapshot : range.slice(widget.snapshot);
    if (intent == AiIntent.edit && range == null && widget.snapshot.length > kMaxAiContextChars) {
      setState(() {
        _error = 'This file is too large to rewrite in one go. Select a region, or open it in the agent.';
        _result = null;
      });
      return;
    }
    final id = ++_request;
    setState(() {
      _busy = true;
      _error = null;
      _raw = null;
      _result = null;
    });
    try {
      final reply = await llm.ask(
        buildAiPrompt(
          path: widget.doc.path,
          language: widget.doc.language,
          fullText: widget.snapshot,
          instruction: instruction,
          intent: intent,
          selection: range,
        ),
        system: intent == AiIntent.edit ? aiEditSystemPrompt : aiAnswerSystemPrompt,
        maxTokens: intent == AiIntent.edit ? aiMaxTokens(region.length) : 4000,
      );
      if (!mounted || id != _request) return;
      if (intent == AiIntent.answer) {
        setState(() => _result = _Answer(reply.trim()));
        return;
      }
      final code = extractFencedCode(reply);
      if (code == null) {
        setState(() {
          _raw = reply.trim();
          _error = 'The model didn\'t return a code block.';
        });
        return;
      }
      final replacement = matchTrailingNewline(region, code);
      final after = range == null ? replacement : range.replace(widget.snapshot, replacement);
      setState(() => _result = _Edit(replacement, after));
    } on LlmException catch (e) {
      if (mounted && id == _request) setState(() => _error = e.message);
    } catch (e) {
      if (mounted && id == _request) setState(() => _error = e);
    } finally {
      if (mounted && id == _request) setState(() => _busy = false);
    }
  }

  void _apply(_Edit edit) {
    final c = widget.controller;
    if (c.text != widget.snapshot) {
      showToast(context, 'The file changed while the AI was working. Run it again.', tone: Tone.warning);
      return;
    }
    final range = widget.range;
    if (range == null) {
      c.selectAll();
      c.replaceSelection(edit.replacement);
    } else {
      c.replaceSelection(
        edit.replacement,
        CodeLineSelection(
          baseIndex: range.startLine,
          baseOffset: range.startColumn,
          extentIndex: range.endLine,
          extentOffset: range.endColumn,
        ),
      );
    }
    Navigator.pop(context);
    showToast(context, 'Applied. Review, then stage when ready.', tone: Tone.success);
  }

  void _agent() {
    final text = _input.text.trim();
    Navigator.pop(context);
    widget.onOpenAgent(text.isEmpty ? 'Improve this code' : text, widget.range);
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final maxResult = MediaQuery.sizeOf(context).height * 0.55;
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(Space.lg, 0, Space.lg, Space.lg),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(Icons.auto_awesome_rounded, color: p.accent, size: 20),
                const SizedBox(width: Space.sm),
                Text('Ask AI', style: context.text.titleMedium),
                const SizedBox(width: Space.sm),
                Flexible(
                  child: Text(
                    '$_target · ${fileName(widget.doc.path)}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: p.textMuted, fontSize: 13),
                  ),
                ),
              ],
            ),
            const SizedBox(height: Space.md),
            TextField(
              controller: _input,
              autofocus: _result == null,
              minLines: 1,
              maxLines: 4,
              textInputAction: TextInputAction.send,
              onSubmitted: (v) => _run(v, classifyInstruction(v)),
              decoration: InputDecoration(
                hintText: 'Describe a change, or ask a question…',
                suffixIcon: IconButton(
                  tooltip: 'Run',
                  onPressed: _busy ? null : () => _run(_input.text, classifyInstruction(_input.text)),
                  icon: Icon(Icons.arrow_upward_rounded, color: p.accent),
                ),
              ),
            ),
            const SizedBox(height: Space.md),
            Wrap(
              spacing: Space.sm,
              runSpacing: Space.sm,
              children: [
                for (final a in AiQuickAction.values)
                  ActionChip(
                    avatar: Icon(a.icon, size: 16, color: p.accent),
                    label: Text(a.label),
                    onPressed: _busy
                        ? null
                        : () {
                            _input.text = a.instruction;
                            _run(a.instruction, a.intent);
                          },
                  ),
                ActionChip(
                  avatar: Icon(Icons.smart_toy_outlined, size: 16, color: p.textMuted),
                  label: const Text('Open in agent'),
                  onPressed: _agent,
                ),
              ],
            ),
            if (_busy) ...[
              const SizedBox(height: Space.lg),
              const LinearProgressIndicator(minHeight: 2),
              const SizedBox(height: Space.sm),
              Text('Thinking…', style: TextStyle(color: p.textMuted, fontSize: 13)),
            ],
            if (_error != null) ...[
              const SizedBox(height: Space.lg),
              Panel(
                borderColor: p.danger.withValues(alpha: 0.4),
                padding: const EdgeInsets.all(Space.md),
                child: Row(
                  children: [
                    Icon(Icons.error_outline_rounded, color: p.danger, size: 18),
                    const SizedBox(width: Space.sm),
                    Expanded(child: Text('$_error', style: TextStyle(color: p.text, fontSize: 13.5))),
                  ],
                ),
              ),
              if (_raw != null && _raw!.isNotEmpty) ...[
                const SizedBox(height: Space.sm),
                ConstrainedBox(
                  constraints: BoxConstraints(maxHeight: maxResult),
                  child: SingleChildScrollView(child: MarkdownView(_raw!, compact: true)),
                ),
              ],
            ],
            if (_result case _Answer(:final markdown)) ...[
              const SizedBox(height: Space.lg),
              Panel(
                padding: const EdgeInsets.all(Space.md),
                child: ConstrainedBox(
                  constraints: BoxConstraints(maxHeight: maxResult),
                  child: SingleChildScrollView(child: MarkdownView(markdown, compact: true)),
                ),
              ),
              const SizedBox(height: Space.sm),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton.icon(
                    onPressed: () => copyToClipboard(context, markdown),
                    icon: const Icon(Icons.content_copy_rounded, size: 16),
                    label: const Text('Copy'),
                  ),
                ],
              ),
            ],
            if (_result case final _Edit edit) ...[
              const SizedBox(height: Space.lg),
              _EditPreview(before: widget.snapshot, after: edit.after, maxHeight: maxResult),
              const SizedBox(height: Space.md),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: () => setState(() => _result = null),
                    child: Text('Discard', style: TextStyle(color: p.textMuted)),
                  ),
                  const SizedBox(width: Space.sm),
                  FilledButton.icon(
                    onPressed: () => _apply(edit),
                    icon: const Icon(Icons.check_rounded, size: 18),
                    label: const Text('Apply'),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _EditPreview extends StatelessWidget {
  const _EditPreview({required this.before, required this.after, required this.maxHeight});

  final String before;
  final String after;
  final double maxHeight;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final diff = LineDiff.compute(before, after);
    return Container(
      decoration: BoxDecoration(
        color: p.canvas,
        borderRadius: const BorderRadius.all(Radii.md),
        border: Border.all(color: p.border),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: Space.md, vertical: Space.sm),
            decoration: BoxDecoration(border: Border(bottom: BorderSide(color: p.border))),
            child: Row(
              children: [
                Text('Proposed change', style: TextStyle(color: p.textMuted, fontSize: 12.5, fontWeight: FontWeight.w600)),
                const Spacer(),
                DiffStat(additions: diff.additions, deletions: diff.deletions),
              ],
            ),
          ),
          ConstrainedBox(
            constraints: BoxConstraints(maxHeight: maxHeight),
            child: SingleChildScrollView(child: DiffView.compare(before: before, after: after)),
          ),
        ],
      ),
    );
  }
}
