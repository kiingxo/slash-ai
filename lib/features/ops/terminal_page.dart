import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:xterm/xterm.dart';

import '../../design/design.dart';
import '../../ops/ops_state.dart';
import '../../ops/ssh_service.dart';
import 'ops_logic.dart';
import 'ops_widgets.dart';

enum _Phase { connecting, live, ended, failed }

/// Full-screen interactive SSH terminal.
class TerminalPage extends ConsumerStatefulWidget {
  const TerminalPage({super.key, required this.serverId});

  final String serverId;

  @override
  ConsumerState<TerminalPage> createState() => _TerminalPageState();
}

class _TerminalPageState extends ConsumerState<TerminalPage> {
  final _terminal = Terminal(maxLines: 10000);
  final _controller = TerminalController();
  final _focus = FocusNode();
  ShellSession? _session;
  final _subs = <StreamSubscription<String>>[];
  _Phase _phase = _Phase.connecting;
  bool _ctrl = false;
  String? _title;
  double _fontSize = 13;

  static bool get _mobile =>
      defaultTargetPlatform == TargetPlatform.iOS || defaultTargetPlatform == TargetPlatform.android;

  @override
  void initState() {
    super.initState();
    _terminal.onOutput = _input;
    _terminal.onResize = (w, h, pw, ph) => _session?.resize(w, h, pw, ph);
    _terminal.onTitleChange = (t) {
      if (mounted) setState(() => _title = t.trim().isEmpty ? null : t.trim());
    };
    if (!kIsWeb) unawaited(_connect());
  }

  @override
  void dispose() {
    _teardown();
    _controller.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _teardown() {
    for (final s in _subs) {
      s.cancel();
    }
    _subs.clear();
    _session?.close();
    _session = null;
  }

  Future<void> _connect() async {
    final server = ref.read(serversProvider.notifier).byId(widget.serverId);
    setState(() => _phase = _Phase.connecting);
    _terminal.write('\x1b[2mConnecting to ${server?.endpoint ?? widget.serverId}…\x1b[0m\r\n');
    try {
      final conn = await ref.read(sshPoolProvider).connect(widget.serverId);
      final session = await conn.shell(width: _terminal.viewWidth, height: _terminal.viewHeight);
      if (!mounted) {
        session.close();
        return;
      }
      _session = session;
      const decoder = Utf8Decoder(allowMalformed: true);
      _subs
        ..add(session.stdout.cast<List<int>>().transform(decoder).listen(_terminal.write))
        ..add(session.stderr.cast<List<int>>().transform(decoder).listen(_terminal.write));
      session.done.then((_) => _ended(session), onError: (Object _) => _ended(session)).ignore();
      session.resize(_terminal.viewWidth, _terminal.viewHeight, 0, 0);
      setState(() => _phase = _Phase.live);
      _focus.requestFocus();
    } catch (e) {
      ref.read(sshPoolProvider).drop(widget.serverId);
      if (!mounted) return;
      _terminal.write('\r\n\x1b[31m$e\x1b[0m\r\n');
      setState(() => _phase = _Phase.failed);
    }
  }

  void _ended(ShellSession session) {
    if (!mounted || !identical(session, _session)) return;
    _teardown();
    _terminal.write('\r\n\x1b[2m[session ended]\x1b[0m\r\n');
    setState(() => _phase = _Phase.ended);
  }

  Future<void> _reconnect() async {
    _teardown();
    _terminal.write('\r\n');
    await _connect();
  }

  /// All keyboard input funnels through here so the sticky Ctrl applies to
  /// soft-keyboard letters too.
  void _input(String data) {
    var out = data;
    if (_ctrl) {
      out = applyCtrl(data);
      setState(() => _ctrl = false);
    }
    _session?.write(out);
  }

  void _extraKey(ExtraKey key) {
    HapticFeedback.selectionClick();
    if (key.isModifier) {
      setState(() => _ctrl = !_ctrl);
      return;
    }
    final seq = extraKeySequence(key, appCursor: _terminal.cursorKeysMode);
    if (seq == null) return;
    if (seq.length == 1) {
      _input(seq);
    } else {
      if (_ctrl) setState(() => _ctrl = false);
      _session?.write(seq);
    }
  }

  Future<void> _paste() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text;
    if (text == null || text.isEmpty) {
      if (mounted) showToast(context, 'Clipboard is empty');
      return;
    }
    _terminal.paste(text);
    _focus.requestFocus();
  }

  void _copy() {
    final sel = _controller.selection;
    if (sel == null) {
      showToast(context, 'Long-press or drag to select text first');
      return;
    }
    copyToClipboard(context, _terminal.buffer.getText(sel));
    _controller.clearSelection();
  }

  TerminalTheme _theme(SlashPalette p) => TerminalTheme(
    cursor: p.accent,
    selection: p.accent.withValues(alpha: 0.35),
    foreground: p.text,
    background: p.canvas,
    black: const Color(0xFF27272A),
    red: p.danger,
    green: p.success,
    yellow: p.warning,
    blue: p.info,
    magenta: const Color(0xFFC084FC),
    cyan: const Color(0xFF22D3EE),
    white: const Color(0xFFD4D4D8),
    brightBlack: p.textFaint,
    brightRed: const Color(0xFFFCA5A5),
    brightGreen: const Color(0xFF6EE7B7),
    brightYellow: const Color(0xFFFDE68A),
    brightBlue: const Color(0xFF93C5FD),
    brightMagenta: const Color(0xFFD8B4FE),
    brightCyan: const Color(0xFF67E8F9),
    brightWhite: const Color(0xFFFAFAFA),
    searchHitBackground: p.warning.withValues(alpha: 0.5),
    searchHitBackgroundCurrent: p.warning,
    searchHitForeground: p.canvas,
  );

  @override
  Widget build(BuildContext context) {
    const p = SlashPalette.dark;
    final server = ref.watch(serversProvider.select((l) => l.where((s) => s.id == widget.serverId).firstOrNull));
    final close = IconButton(
      tooltip: 'Close',
      onPressed: () => context.canPop() ? context.pop() : Navigator.maybePop(context),
      icon: const Icon(Icons.close_rounded),
    );
    if (kIsWeb) {
      return Scaffold(
        appBar: AppBar(leading: close, title: const Text('Terminal')),
        body: const SshUnavailable(),
      );
    }
    final (tone, label) = switch (_phase) {
      _Phase.connecting => (Tone.neutral, 'connecting'),
      _Phase.live => (Tone.success, 'live'),
      _Phase.ended => (Tone.neutral, 'ended'),
      _Phase.failed => (Tone.danger, 'failed'),
    };
    return Theme(
      data: Theme.of(context).copyWith(extensions: [p]),
      child: Scaffold(
        backgroundColor: p.canvas,
        appBar: AppBar(
          backgroundColor: p.surface,
          foregroundColor: p.text,
          leading: close,
          titleSpacing: 0,
          title: Row(
            children: [
              StatusDot(tone: tone, pulse: _phase == _Phase.connecting),
              const SizedBox(width: Space.sm),
              Flexible(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      server?.name ?? 'Terminal',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 16),
                    ),
                    Text(
                      _title ?? '${server?.endpoint ?? ''} · $label',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: SlashTheme.mono(size: 11, color: p.textMuted),
                    ),
                  ],
                ),
              ),
            ],
          ),
          actions: [
            IconButton(
              tooltip: 'Paste',
              onPressed: _session == null ? null : _paste,
              icon: const Icon(Icons.content_paste_rounded),
            ),
            IconButton(tooltip: 'Copy selection', onPressed: _copy, icon: const Icon(Icons.copy_rounded)),
            PopupMenuButton<String>(
              tooltip: 'More',
              onSelected: (v) {
                switch (v) {
                  case 'bigger':
                    setState(() => _fontSize = (_fontSize + 1).clamp(9, 22));
                  case 'smaller':
                    setState(() => _fontSize = (_fontSize - 1).clamp(9, 22));
                  case 'clear':
                    _terminal.buffer.clear();
                    _terminal.buffer.setCursor(0, 0);
                    _session?.write('\x0c');
                  case 'reconnect':
                    _reconnect();
                }
              },
              itemBuilder: (_) => const [
                PopupMenuItem(
                  value: 'bigger',
                  child: ListTile(leading: Icon(Icons.text_increase_rounded), title: Text('Larger text'), dense: true),
                ),
                PopupMenuItem(
                  value: 'smaller',
                  child: ListTile(leading: Icon(Icons.text_decrease_rounded), title: Text('Smaller text'), dense: true),
                ),
                PopupMenuItem(
                  value: 'clear',
                  child: ListTile(leading: Icon(Icons.clear_all_rounded), title: Text('Clear screen'), dense: true),
                ),
                PopupMenuItem(
                  value: 'reconnect',
                  child: ListTile(leading: Icon(Icons.refresh_rounded), title: Text('Reconnect'), dense: true),
                ),
              ],
            ),
          ],
        ),
        body: SafeArea(
          top: false,
          child: Column(
            children: [
              Expanded(
                child: Stack(
                  children: [
                    Positioned.fill(
                      child: TerminalView(
                        _terminal,
                        controller: _controller,
                        focusNode: _focus,
                        autofocus: true,
                        theme: _theme(p),
                        textStyle: TerminalStyle.fromTextStyle(SlashTheme.mono(size: _fontSize).copyWith(height: 1.25)),
                        padding: const EdgeInsets.all(Space.sm),
                        keyboardAppearance: Brightness.dark,
                        deleteDetection: _mobile,
                        readOnly: _phase != _Phase.live,
                      ),
                    ),
                    if (_phase == _Phase.ended || _phase == _Phase.failed)
                      Positioned(
                        left: Space.lg,
                        right: Space.lg,
                        bottom: Space.lg,
                        child: Center(
                          child: _SessionBanner(failed: _phase == _Phase.failed, onReconnect: _reconnect),
                        ),
                      ),
                  ],
                ),
              ),
              if (_mobile && _phase == _Phase.live) _ExtraKeysBar(ctrl: _ctrl, onKey: _extraKey),
            ],
          ),
        ),
      ),
    );
  }
}

class _SessionBanner extends StatelessWidget {
  const _SessionBanner({required this.failed, required this.onReconnect});

  final bool failed;
  final VoidCallback onReconnect;

  @override
  Widget build(BuildContext context) {
    const p = SlashPalette.dark;
    return Material(
      color: p.overlay,
      shape: RoundedRectangleBorder(
        borderRadius: const BorderRadius.all(Radii.lg),
        side: BorderSide(color: p.borderStrong),
      ),
      elevation: 8,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(Space.lg, Space.sm, Space.sm, Space.sm),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              failed ? Icons.link_off_rounded : Icons.power_settings_new_rounded,
              size: 18,
              color: failed ? p.danger : p.textMuted,
            ),
            const SizedBox(width: Space.sm),
            Text(failed ? 'Could not open a shell' : 'Session ended', style: const TextStyle(color: Color(0xFFF4F4F5))),
            const SizedBox(width: Space.md),
            FilledButton.icon(
              onPressed: onReconnect,
              icon: const Icon(Icons.refresh_rounded, size: 18),
              label: const Text('Reconnect'),
            ),
          ],
        ),
      ),
    );
  }
}

/// Row of keys missing from phone keyboards.
class _ExtraKeysBar extends StatelessWidget {
  const _ExtraKeysBar({required this.ctrl, required this.onKey});

  final bool ctrl;
  final ValueChanged<ExtraKey> onKey;

  static const _keys = [
    ExtraKey.esc,
    ExtraKey.tab,
    ExtraKey.ctrl,
    ExtraKey.up,
    ExtraKey.down,
    ExtraKey.left,
    ExtraKey.right,
    ExtraKey.pipe,
    ExtraKey.tilde,
    ExtraKey.slash,
    ExtraKey.dash,
    ExtraKey.home,
    ExtraKey.end,
  ];

  @override
  Widget build(BuildContext context) {
    const p = SlashPalette.dark;
    return Container(
      height: 46,
      decoration: BoxDecoration(
        color: p.surface,
        border: Border(top: BorderSide(color: p.border)),
      ),
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: Space.xs, vertical: 6),
        children: [
          for (final k in _keys)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 3),
              child: _KeyCap(label: k.label, active: k.isModifier && ctrl, onTap: () => onKey(k)),
            ),
        ],
      ),
    );
  }
}

class _KeyCap extends StatelessWidget {
  const _KeyCap({required this.label, required this.active, required this.onTap});

  final String label;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    const p = SlashPalette.dark;
    return Material(
      color: active ? p.accent : p.raised,
      shape: RoundedRectangleBorder(
        borderRadius: const BorderRadius.all(Radii.sm),
        side: BorderSide(color: active ? p.accent : p.borderStrong),
      ),
      child: InkWell(
        onTap: onTap,
        borderRadius: const BorderRadius.all(Radii.sm),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minWidth: 40),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10),
            child: Center(
              child: Text(
                label,
                style: SlashTheme.mono(size: 13, color: active ? p.onAccent : p.text, weight: FontWeight.w600),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
