import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../ai/agent/prompts.dart';
import '../../ai/agent/tool.dart';
import '../../commands/command.dart';
import '../../commands/registry.dart';
import '../../core/util/fuzzy.dart';
import '../../design/design.dart';
import 'agent_state.dart';

IconData modeIcon(AgentMode mode) => switch (mode) {
  AgentMode.build => Icons.auto_awesome_rounded,
  AgentMode.ask => Icons.forum_rounded,
  AgentMode.ops => Icons.dns_rounded,
};

Tone modeTone(AgentMode mode) => switch (mode) {
  AgentMode.build => Tone.accent,
  AgentMode.ask => Tone.info,
  AgentMode.ops => Tone.warning,
};

/// Segmented Build / Ask / Ops picker.
class ModePicker extends StatelessWidget {
  const ModePicker({super.key, required this.value, required this.onChanged, this.enabled = true});

  final AgentMode value;
  final ValueChanged<AgentMode> onChanged;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    return SegmentedButton<AgentMode>(
      showSelectedIcon: false,
      style: SegmentedButton.styleFrom(
        visualDensity: VisualDensity.compact,
        selectedBackgroundColor: context.palette.accentSoft,
        selectedForegroundColor: context.palette.text,
        side: BorderSide(color: context.palette.border),
      ),
      segments: [
        for (final m in AgentMode.values)
          ButtonSegment(
            value: m,
            icon: Icon(modeIcon(m), size: 16),
            label: Text(m.label),
            tooltip: m.blurb,
          ),
      ],
      selected: {value},
      onSelectionChanged: enabled ? (s) => onChanged(s.first) : null,
    );
  }
}

/// Multiline prompt input with send/stop, Enter-to-send on hardware
/// keyboards, and inline `/command` suggestions.
class Composer extends StatefulWidget {
  const Composer({
    super.key,
    required this.onSubmit,
    this.onCommand,
    this.onStop,
    this.running = false,
    this.hint = 'Ask Slash to build, fix or explain…',
    this.autofocus = false,
  });

  final ValueChanged<String> onSubmit;

  /// Called with raw `/command args` input; when null, commands are sent
  /// as plain text.
  final ValueChanged<String>? onCommand;
  final VoidCallback? onStop;
  final bool running;
  final String hint;
  final bool autofocus;

  @override
  State<Composer> createState() => _ComposerState();
}

class _ComposerState extends State<Composer> {
  final _controller = TextEditingController();
  late final _focus = FocusNode(onKeyEvent: _onKey);

  @override
  void initState() {
    super.initState();
    _controller.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _controller.dispose();
    _focus.dispose();
    super.dispose();
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.enter &&
        !HardwareKeyboard.instance.isShiftPressed) {
      _submit();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _submit() {
    final text = _controller.text.trim();
    if (text.isEmpty || widget.running) return;
    if (parseCommand(text) != null && widget.onCommand != null) {
      widget.onCommand!(text);
    } else {
      widget.onSubmit(text);
    }
    _controller.clear();
  }

  List<SlashCommand> get _suggestions {
    final parsed = parseCommand(_controller.text);
    if (parsed == null || widget.onCommand == null || _controller.text.contains(' ')) return const [];
    return fuzzyRank(parsed.$1, builtInCommands, (c) => c.searchText, limit: 5);
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final suggestions = _suggestions;
    final canSend = _controller.text.trim().isNotEmpty && !widget.running;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (suggestions.isNotEmpty)
          Panel(
            padding: const EdgeInsets.all(Space.xs),
            color: p.overlay,
            child: Column(
              children: [
                for (final c in suggestions)
                  ListTile(
                    dense: true,
                    leading: Icon(c.icon, size: 18),
                    title: Text(c.hint == null ? c.trigger : '${c.trigger} ${c.hint}'),
                    subtitle: Text(c.title, style: TextStyle(color: p.textMuted, fontSize: 12)),
                    onTap: () {
                      _controller.text = '${c.trigger} ';
                      _controller.selection = TextSelection.collapsed(offset: _controller.text.length);
                      _focus.requestFocus();
                      if (c.hint == null) _submit();
                    },
                  ),
              ],
            ),
          ),
        if (suggestions.isNotEmpty) const SizedBox(height: Space.sm),
        Container(
          decoration: BoxDecoration(
            color: p.surface,
            borderRadius: const BorderRadius.all(Radii.lg),
            border: Border.all(color: _focus.hasFocus ? p.accent.withValues(alpha: 0.6) : p.border),
            boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.18), blurRadius: 24, offset: const Offset(0, 8))],
          ),
          padding: const EdgeInsets.fromLTRB(Space.md, Space.xs, Space.xs, Space.xs),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Expanded(
                child: TextField(
                  controller: _controller,
                  focusNode: _focus,
                  autofocus: widget.autofocus,
                  minLines: 1,
                  maxLines: 8,
                  textInputAction: TextInputAction.newline,
                  keyboardType: TextInputType.multiline,
                  decoration: InputDecoration(
                    hintText: widget.hint,
                    filled: false,
                    border: InputBorder.none,
                    enabledBorder: InputBorder.none,
                    focusedBorder: InputBorder.none,
                    contentPadding: const EdgeInsets.symmetric(vertical: 12),
                  ),
                ),
              ),
              const SizedBox(width: Space.xs),
              Padding(
                padding: const EdgeInsets.only(bottom: 2),
                child: widget.running
                    ? IconButton.filledTonal(
                        tooltip: 'Stop',
                        onPressed: widget.onStop,
                        icon: const Icon(Icons.stop_rounded),
                      )
                    : IconButton.filled(
                        tooltip: 'Send (↵)',
                        onPressed: canSend ? _submit : null,
                        style: IconButton.styleFrom(
                          backgroundColor: p.accent,
                          disabledBackgroundColor: p.raised,
                          foregroundColor: p.onAccent,
                        ),
                        icon: const Icon(Icons.arrow_upward_rounded),
                      ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// One tool call in the activity feed, expandable to show its output.
class ToolCallTile extends StatefulWidget {
  const ToolCallTile({super.key, required this.activity});

  final ToolActivity activity;

  @override
  State<ToolCallTile> createState() => _ToolCallTileState();
}

class _ToolCallTileState extends State<ToolCallTile> {
  bool _open = false;

  IconData get _icon => switch (widget.activity.name) {
    'read_file' => Icons.description_outlined,
    'list_files' => Icons.folder_open_rounded,
    'search_code' => Icons.manage_search_rounded,
    'write_file' || 'edit_file' => Icons.edit_note_rounded,
    'delete_file' => Icons.delete_outline_rounded,
    'view_changes' => Icons.difference_outlined,
    'run_command' => Icons.terminal_rounded,
    'server_status' || 'list_servers' => Icons.monitor_heart_outlined,
    'get_ci_failure_logs' || 'list_ci_runs' => Icons.play_circle_outline_rounded,
    'post_comment' => Icons.chat_outlined,
    _ when widget.activity.name.contains('pull') => Icons.merge_type_rounded,
    _ when widget.activity.name.contains('issue') => Icons.adjust_rounded,
    _ => Icons.build_circle_outlined,
  };

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final a = widget.activity;
    final color = !a.done
        ? p.accent
        : a.isError
        ? p.danger
        : a.risk == ToolRisk.stage
        ? p.success
        : p.textMuted;
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            borderRadius: const BorderRadius.all(Radii.sm),
            onTap: a.done ? () => setState(() => _open = !_open) : null,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 5, horizontal: 2),
              child: Row(
                children: [
                  if (!a.done)
                    SizedBox.square(dimension: 14, child: CircularProgressIndicator(strokeWidth: 1.8, color: p.accent))
                  else
                    Icon(a.isError ? Icons.error_outline_rounded : _icon, size: 15, color: color),
                  const SizedBox(width: Space.sm),
                  Expanded(
                    child: Text(
                      a.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: SlashTheme.mono(size: 12, color: a.done ? p.textMuted : p.text),
                    ),
                  ),
                  if (a.elapsed != null && a.elapsed! > Duration.zero)
                    Text('${(a.elapsed!.inMilliseconds / 1000).toStringAsFixed(1)}s', style: TextStyle(fontSize: 11, color: p.textFaint)),
                  if (a.done) Icon(_open ? Icons.expand_less_rounded : Icons.expand_more_rounded, size: 16, color: p.textFaint),
                ],
              ),
            ),
          ),
          if (_open && a.output != null)
            Padding(
              padding: const EdgeInsets.only(left: 22, bottom: 6),
              child: CodeBlock(code: a.output!, label: a.name, maxHeight: 280),
            ),
        ],
      ),
    );
  }
}

/// Inline card asking the user to allow a live action.
class ApprovalCard extends StatelessWidget {
  const ApprovalCard({super.key, required this.approval, required this.onAnswer});

  final PendingApproval approval;
  final ValueChanged<bool> onAnswer;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final input = approval.call.input;
    final detail = input['command'] ?? input['body'];
    return Panel(
      borderColor: p.warning.withValues(alpha: 0.6),
      color: p.warning.withValues(alpha: 0.06),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.shield_outlined, color: p.warning, size: 18),
              const SizedBox(width: Space.sm),
              Expanded(child: Text('Approve this action?', style: context.text.titleSmall)),
              const Pill('needs you', tone: Tone.warning),
            ],
          ),
          const SizedBox(height: Space.sm),
          Text(approval.label, style: TextStyle(color: p.textMuted)),
          if (detail != null) ...[
            const SizedBox(height: Space.sm),
            CodeBlock(code: '$detail', label: approval.call.name, wrap: true),
          ],
          const SizedBox(height: Space.md),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              OutlinedButton(onPressed: () => onAnswer(false), child: const Text('Deny')),
              const SizedBox(width: Space.sm),
              FilledButton.icon(
                onPressed: () => onAnswer(true),
                icon: const Icon(Icons.check_rounded, size: 18),
                label: const Text('Allow'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Animated "Thinking…" indicator with an expandable summary.
class ThinkingIndicator extends StatefulWidget {
  const ThinkingIndicator({super.key, required this.text, this.active = true});

  final String text;
  final bool active;

  @override
  State<ThinkingIndicator> createState() => _ThinkingIndicatorState();
}

class _ThinkingIndicatorState extends State<ThinkingIndicator> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final hasText = widget.text.trim().isNotEmpty;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        InkWell(
          onTap: hasText ? () => setState(() => _open = !_open) : null,
          borderRadius: const BorderRadius.all(Radii.sm),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                StatusDot(tone: Tone.accent, pulse: widget.active),
                const SizedBox(width: 6),
                Text(widget.active ? 'Thinking…' : 'Thought', style: TextStyle(color: p.textMuted, fontStyle: FontStyle.italic)),
                if (hasText) Icon(_open ? Icons.expand_less_rounded : Icons.expand_more_rounded, size: 16, color: p.textFaint),
              ],
            ),
          ),
        ),
        if (_open && hasText)
          Padding(
            padding: const EdgeInsets.only(left: 20, bottom: Space.sm),
            child: Text(widget.text.trim(), style: TextStyle(color: p.textMuted, fontSize: 13, height: 1.5)),
          ),
      ],
    );
  }
}

/// Session row for the hub.
class SessionTile extends ConsumerWidget {
  const SessionTile({super.key, required this.session, required this.onTap, this.selected = false});

  final AgentSession session;
  final VoidCallback onTap;
  final bool selected;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = context.palette;
    final running = ref.watch(agentProvider(session.id).select((r) => r.running));
    return Padding(
      padding: const EdgeInsets.only(bottom: Space.sm),
      child: Panel(
        onTap: onTap,
        color: selected ? p.accentSoft : null,
        padding: const EdgeInsets.all(Space.md),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(modeIcon(session.mode), size: 18, color: modeTone(session.mode).color(p)),
            const SizedBox(width: Space.md),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(session.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w600)),
                  if (session.preview.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    Text(
                      session.preview.replaceAll(RegExp(r'[#*`>\n]+'), ' ').trim(),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: p.textMuted, fontSize: 13),
                    ),
                  ],
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      if (running) ...[const StatusDot(tone: Tone.accent, pulse: true), const SizedBox(width: 4)],
                      Text(
                        [if (session.repo != null) session.repo!, _ago(session.updatedAt)].join(' · '),
                        style: TextStyle(color: p.textFaint, fontSize: 12),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  static String _ago(DateTime t) {
    final d = DateTime.now().difference(t);
    if (d.inMinutes < 1) return 'just now';
    if (d.inHours < 1) return '${d.inMinutes}m ago';
    if (d.inDays < 1) return '${d.inHours}h ago';
    return '${d.inDays}d ago';
  }
}
