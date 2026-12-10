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
  AgentMode.ask => Tone.neutral,
  AgentMode.ops => Tone.info,
};

/// BUILD / ASK / OPS tab strip with an accent underline.
class ModePicker extends StatelessWidget {
  const ModePicker({super.key, required this.value, required this.onChanged, this.enabled = true});

  final AgentMode value;
  final ValueChanged<AgentMode> onChanged;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Row(
      children: [
        for (final m in AgentMode.values)
          Tooltip(
            message: m.blurb,
            child: InkWell(
              onTap: enabled ? () => onChanged(m) : null,
              child: AnimatedContainer(
                duration: Motion.fast,
                height: 40,
                padding: const EdgeInsets.symmetric(horizontal: 14),
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  border: Border(bottom: BorderSide(color: m == value ? p.accent : Colors.transparent, width: 2)),
                ),
                child: Text(
                  m.label.toUpperCase(),
                  style: SlashTheme.label(p, size: 11, color: m == value ? p.text : p.textFaint),
                ),
              ),
            ),
          ),
      ],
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
    this.header,
  });

  /// Optional strip above the input, e.g. a [ModePicker].
  final Widget? header;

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
            border: Border.all(color: _focus.hasFocus ? p.borderStrong : p.border),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (widget.header != null)
                DecoratedBox(
                  decoration: BoxDecoration(border: Border(bottom: BorderSide(color: p.border))),
                  child: Padding(padding: const EdgeInsets.symmetric(horizontal: 6), child: widget.header),
                ),
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 6, 6, 6),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(bottom: 11),
                      child: Text('›', style: SlashTheme.mono(size: 18, color: p.accent, height: 1)),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: TextField(
                        controller: _controller,
                        focusNode: _focus,
                        autofocus: widget.autofocus,
                        minLines: 1,
                        maxLines: 8,
                        style: const TextStyle(fontSize: 15.5, height: 1.4),
                        textInputAction: TextInputAction.newline,
                        keyboardType: TextInputType.multiline,
                        decoration: InputDecoration(
                          hintText: widget.hint,
                          filled: false,
                          border: InputBorder.none,
                          enabledBorder: InputBorder.none,
                          focusedBorder: InputBorder.none,
                          contentPadding: const EdgeInsets.symmetric(vertical: 11),
                        ),
                      ),
                    ),
                    const SizedBox(width: Space.sm),
                    _SendKey(
                      running: widget.running,
                      enabled: canSend,
                      onSend: _submit,
                      onStop: widget.onStop,
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _SendKey extends StatelessWidget {
  const _SendKey({required this.running, required this.enabled, required this.onSend, this.onStop});

  final bool running;
  final bool enabled;
  final VoidCallback onSend;
  final VoidCallback? onStop;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final bg = running ? p.raised : (enabled ? p.accent : p.raised);
    return Tooltip(
      message: running ? 'Stop' : 'Send (↵)',
      child: Material(
        color: bg,
        shape: RoundedRectangleBorder(
          borderRadius: const BorderRadius.all(Radii.md),
          side: BorderSide(color: running ? p.borderStrong : bg),
        ),
        child: InkWell(
          borderRadius: const BorderRadius.all(Radii.md),
          onTap: running ? onStop : (enabled ? onSend : null),
          child: SizedBox.square(
            dimension: kTouch,
            child: Center(
              child: running
                  ? Container(width: 11, height: 11, decoration: BoxDecoration(color: p.text, borderRadius: const BorderRadius.all(Radius.circular(2))))
                  : Icon(Icons.arrow_upward_rounded, size: 20, color: enabled ? p.onAccent : p.textFaint),
            ),
          ),
        ),
      ),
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

  String get _verb => switch (widget.activity.name) {
    'read_file' => 'read',
    'list_files' => 'list',
    'search_code' => 'search',
    'write_file' => 'write',
    'edit_file' => 'edit',
    'delete_file' => 'delete',
    'view_changes' => 'diff',
    'run_command' => 'run',
    'server_status' => 'status',
    'list_servers' => 'fleet',
    'post_comment' => 'comment',
    'get_ci_failure_logs' => 'logs',
    'list_ci_runs' => 'ci',
    final n => n.split('_').first,
  };

  String get _target {
    final label = widget.activity.label;
    if (label.contains(' · ')) return label.split(' · ').skip(1).join(' · ');
    final space = label.indexOf(' ');
    return space < 0 ? label : label.substring(space + 1);
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final a = widget.activity;
    final staging = a.risk != ToolRisk.read;
    final verbColor = staging ? p.accent : p.textFaint;
    final result = !a.done
        ? null
        : a.isError
        ? '✗ failed'
        : a.elapsed != null && a.elapsed! > Duration.zero
        ? '✓ ${(a.elapsed!.inMilliseconds / 1000).toStringAsFixed(1)}s'
        : '✓';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InkWell(
          onTap: a.done && (a.output?.isNotEmpty ?? false) ? () => setState(() => _open = !_open) : null,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 38),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Row(
                children: [
                  SizedBox(width: 52, child: Text(_verb, style: SlashTheme.mono(size: 12, color: verbColor, height: 1.3))),
                  Expanded(
                    child: Text(
                      _target,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: SlashTheme.mono(size: 12, color: p.text, height: 1.3),
                    ),
                  ),
                  const SizedBox(width: Space.sm),
                  if (result == null)
                    SizedBox.square(dimension: 12, child: CircularProgressIndicator(strokeWidth: 1.6, color: p.accent))
                  else
                    Text(result, style: SlashTheme.mono(size: 11.5, color: a.isError ? p.danger : p.textFaint, height: 1.3)),
                ],
              ),
            ),
          ),
        ),
        if (_open && a.output != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(Space.sm, 0, Space.sm, Space.sm),
            child: CodeBlock(code: a.output!, label: a.name, maxHeight: 280),
          ),
      ],
    );
  }
}

/// Hairline-ruled group of consecutive tool calls.
class ToolGroup extends StatelessWidget {
  const ToolGroup({super.key, required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: DecoratedBox(
        decoration: BoxDecoration(
          border: Border.all(color: p.border),
          borderRadius: const BorderRadius.all(Radii.md),
        ),
        child: ClipRRect(
          borderRadius: const BorderRadius.all(Radii.md),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final (i, c) in children.indexed) ...[
                if (i > 0) Divider(height: 1, color: p.border.withValues(alpha: 0.6)),
                c,
              ],
            ],
          ),
        ),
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
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: Color.alphaBlend(p.accent.withValues(alpha: 0.06), p.surface),
        border: Border.all(color: p.accent),
        borderRadius: const BorderRadius.all(Radii.lg),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const Pill('live', tone: Tone.accent, solid: true),
              const SizedBox(width: Space.sm),
              Expanded(child: Text(approval.label, style: const TextStyle(fontWeight: FontWeight.w600))),
            ],
          ),
          if (detail != null) ...[
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
              decoration: BoxDecoration(
                color: p.canvas,
                border: Border.all(color: p.border),
                borderRadius: const BorderRadius.all(Radii.sm),
              ),
              child: SelectableText(
                approval.call.name == 'run_command' ? '\$ $detail' : '$detail',
                style: SlashTheme.mono(size: 12, color: p.text),
              ),
            ),
          ],
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(child: FilledButton(onPressed: () => onAnswer(true), child: const Text('Allow once'))),
              const SizedBox(width: Space.sm),
              Expanded(child: OutlinedButton(onPressed: () => onAnswer(false), child: const Text('Deny'))),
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
                Text(widget.active ? 'thinking…' : 'thought', style: SlashTheme.mono(size: 11.5, color: p.textFaint, height: 1.2)),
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

/// Session row: mode tag, title, preview, age.
class SessionTile extends ConsumerWidget {
  const SessionTile({super.key, required this.session, required this.onTap, this.selected = false, this.compact = false});

  final AgentSession session;
  final VoidCallback onTap;
  final bool selected;

  /// One line, no preview (dashboard lists).
  final bool compact;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = context.palette;
    final running = ref.watch(agentProvider(session.id).select((r) => r.running));
    final tone = modeTone(session.mode);
    final preview = session.preview.replaceAll(RegExp(r'[#*`>\n]+'), ' ').trim();
    return Material(
      color: selected ? p.raised : Colors.transparent,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: Space.lg, vertical: compact ? 12 : 14),
          child: Row(
            crossAxisAlignment: compact ? CrossAxisAlignment.center : CrossAxisAlignment.start,
            children: [
              SizedBox(width: 52, child: Align(alignment: Alignment.centerLeft, child: Pill(session.mode.label, tone: tone))),
              const SizedBox(width: Space.sm),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(session.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w500)),
                    if (!compact && preview.isNotEmpty) ...[
                      const SizedBox(height: 3),
                      Text(preview, maxLines: 2, overflow: TextOverflow.ellipsis, style: TextStyle(color: p.textMuted, fontSize: 13, height: 1.4)),
                    ],
                    if (!compact && session.repo != null) ...[
                      const SizedBox(height: 4),
                      Text(session.repo!, style: SlashTheme.mono(size: 11, color: p.textFaint, height: 1.2)),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: Space.sm),
              if (running)
                const StatusDot(tone: Tone.accent, pulse: true)
              else
                Text(_ago(session.updatedAt), style: SlashTheme.mono(size: 11.5, color: p.textFaint, height: 1.2)),
            ],
          ),
        ),
      ),
    );
  }

  static String _ago(DateTime t) {
    final d = DateTime.now().difference(t);
    if (d.inMinutes < 1) return 'now';
    if (d.inHours < 1) return '${d.inMinutes}m';
    if (d.inDays < 1) return '${d.inHours}h';
    return '${d.inDays}d';
  }
}
