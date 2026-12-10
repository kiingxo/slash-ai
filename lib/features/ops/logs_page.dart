import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../ai/ai_settings.dart';
import '../../ai/llm.dart';
import '../../app/routes.dart';
import '../../design/design.dart';
import '../../ops/ops_state.dart';
import '../../ops/ssh_service.dart';
import '../shell/page_scaffold.dart';
import 'ops_logic.dart';
import 'ops_widgets.dart';

enum _Stream { connecting, live, ended, failed }

/// Live tail of a container's or service's logs.
class LogsPage extends ConsumerStatefulWidget {
  const LogsPage({super.key, required this.serverId, required this.kind, required this.name});

  final String serverId;

  /// `container` or `service`.
  final String kind;
  final String name;

  @override
  ConsumerState<LogsPage> createState() => _LogsPageState();
}

class _LogsPageState extends ConsumerState<LogsPage> {
  static const _cap = 5000;
  static const _explainLines = 300;

  final _lines = <String>[];
  final _pending = <String>[];
  final _scroll = ScrollController();
  final _filter = TextEditingController();
  LineAssembler _assembler = LineAssembler();
  StreamSubscription<String>? _sub;
  Timer? _flush;
  _Stream _state = _Stream.connecting;
  String? _error;
  bool _paused = false;
  bool _follow = true;
  int _dropped = 0;
  String _query = '';

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_onScroll);
    if (!kIsWeb) unawaited(_start());
  }

  @override
  void dispose() {
    _sub?.cancel();
    _flush?.cancel();
    _scroll.dispose();
    _filter.dispose();
    super.dispose();
  }

  String _command() => widget.kind == 'service'
      ? OpsCommands.serviceLogs(widget.name, lines: 500, follow: true)
      : OpsCommands.containerLogs(widget.name, tail: 500, follow: true);

  Future<void> _start() async {
    await _sub?.cancel();
    _assembler = LineAssembler();
    setState(() {
      _state = _Stream.connecting;
      _error = null;
    });
    try {
      final command = _command();
      final conn = await ref.read(sshPoolProvider).connect(widget.serverId);
      if (!mounted) return;
      _sub = conn
          .follow(command)
          .listen(
            _onChunk,
            onError: (Object e) {
              if (mounted) setState(() => _error = '$e');
            },
            onDone: () {
              final rest = _assembler.flush();
              if (rest != null) _accept([rest]);
              if (mounted) setState(() => _state = _error == null ? _Stream.ended : _Stream.failed);
            },
          );
      setState(() => _state = _Stream.live);
    } catch (e) {
      ref.read(sshPoolProvider).drop(widget.serverId);
      if (mounted) {
        setState(() {
          _state = _Stream.failed;
          _error = '$e';
        });
      }
    }
  }

  void _onChunk(String chunk) {
    final lines = _assembler.push(chunk);
    if (lines.isNotEmpty) _accept(lines);
  }

  void _accept(List<String> lines) {
    if (_paused) {
      appendCapped(_pending, lines, cap: _cap);
      _schedule();
      return;
    }
    _dropped += appendCapped(_lines, lines, cap: _cap);
    _schedule();
  }

  /// Coalesces bursts of output into one rebuild per frame-ish.
  void _schedule() {
    if (_flush?.isActive ?? false) return;
    _flush = Timer(const Duration(milliseconds: 80), () {
      if (!mounted) return;
      setState(() {});
      if (_follow && !_paused) _jumpToEnd();
    });
  }

  void _jumpToEnd({bool animate = false}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_scroll.hasClients) return;
      final end = _scroll.position.maxScrollExtent;
      if (animate) {
        _scroll.animateTo(end, duration: Motion.medium, curve: Motion.curve);
      } else {
        _scroll.jumpTo(end);
      }
    });
  }

  void _onScroll() {
    if (!_scroll.hasClients) return;
    final pos = _scroll.position;
    final atEnd = pos.pixels >= pos.maxScrollExtent - 32;
    if (atEnd != _follow) setState(() => _follow = atEnd);
  }

  void _togglePause() {
    setState(() {
      _paused = !_paused;
      if (!_paused && _pending.isNotEmpty) {
        _dropped += appendCapped(_lines, _pending, cap: _cap);
        _pending.clear();
      }
    });
    if (!_paused && _follow) _jumpToEnd();
  }

  void _clear() => setState(() {
    _lines.clear();
    _pending.clear();
    _dropped = 0;
  });

  List<String> get _visible =>
      _query.isEmpty ? _lines : _lines.where((l) => l.toLowerCase().contains(_query.toLowerCase())).toList();

  Future<void> _explain() async {
    final llm = ref.read(llmProvider);
    if (llm == null) {
      showToast(
        context,
        'Connect an AI provider in Settings to explain logs.',
        tone: Tone.warning,
        actionLabel: 'Settings',
        onAction: () => context.push(Routes.settings),
      );
      return;
    }
    if (_lines.isEmpty) {
      showToast(context, 'No log lines yet.');
      return;
    }
    final tail = _lines.length > _explainLines ? _lines.sublist(_lines.length - _explainLines) : List.of(_lines);
    final server = ref.read(serversProvider.notifier).byId(widget.serverId);
    final answer = llm.ask(
      explainLogsPrompt(server: server?.name ?? widget.serverId, kind: widget.kind, name: widget.name, lines: tail),
      system:
          'You are a senior site reliability engineer. Be concise and specific. '
          'Use short Markdown sections: **Summary**, **Likely cause**, **Next steps**. '
          'Quote exact log lines when useful. Never invent lines that are not in the logs.',
      maxTokens: 2000,
    );
    await showOpsSheet<void>(
      context,
      title: 'Explain ${widget.name}',
      builder: (_) => _Explanation(answer: answer, lineCount: tail.length),
    );
  }

  @override
  Widget build(BuildContext context) {
    final server = ref.watch(serversProvider.select((l) => l.where((s) => s.id == widget.serverId).firstOrNull));
    final title = widget.name;
    if (kIsWeb) return PageScaffold(title: title, showBack: true, body: const SshUnavailable());
    final p = context.palette;
    final visible = _visible;
    final (tone, label) = switch (_state) {
      _Stream.connecting => (Tone.neutral, 'Connecting'),
      _Stream.live => _paused ? (Tone.warning, 'Paused') : (Tone.success, 'Live'),
      _Stream.ended => (Tone.neutral, 'Ended'),
      _Stream.failed => (Tone.danger, 'Failed'),
    };
    return PageScaffold(
      title: title,
      subtitle: '${widget.kind == 'service' ? 'Service' : 'Container'} logs · ${server?.name ?? ''}',
      showBack: true,
      actions: [
        IconButton(
          tooltip: _paused ? 'Resume' : 'Pause',
          onPressed: _state == _Stream.live ? _togglePause : null,
          icon: Icon(_paused ? Icons.play_arrow_rounded : Icons.pause_rounded),
        ),
        IconButton(
          tooltip: 'Explain with AI',
          onPressed: _explain,
          icon: Icon(Icons.auto_awesome_rounded, color: p.accent),
        ),
        PopupMenuButton<String>(
          tooltip: 'More',
          onSelected: (v) {
            switch (v) {
              case 'copy':
                copyToClipboard(context, visible.join('\n'), label: 'Copied ${visible.length} lines');
              case 'clear':
                _clear();
              case 'restart':
                _start();
            }
          },
          itemBuilder: (_) => const [
            PopupMenuItem(
              value: 'copy',
              child: ListTile(leading: Icon(Icons.copy_rounded), title: Text('Copy lines'), dense: true),
            ),
            PopupMenuItem(
              value: 'clear',
              child: ListTile(leading: Icon(Icons.clear_all_rounded), title: Text('Clear'), dense: true),
            ),
            PopupMenuItem(
              value: 'restart',
              child: ListTile(leading: Icon(Icons.refresh_rounded), title: Text('Restart stream'), dense: true),
            ),
          ],
        ),
      ],
      body: Column(
        children: [
          Container(
            padding: const EdgeInsets.fromLTRB(Space.md, Space.sm, Space.md, Space.sm),
            decoration: BoxDecoration(
              border: Border(bottom: BorderSide(color: p.border)),
            ),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _filter,
                    onChanged: (v) => setState(() => _query = v),
                    style: SlashTheme.mono(size: 12.5, color: p.text),
                    decoration: InputDecoration(
                      isDense: true,
                      hintText: 'Filter lines',
                      prefixIcon: const Icon(Icons.filter_list_rounded, size: 18),
                      suffixIcon: _query.isEmpty
                          ? null
                          : IconButton(
                              icon: const Icon(Icons.close_rounded, size: 16),
                              onPressed: () {
                                _filter.clear();
                                setState(() => _query = '');
                              },
                            ),
                    ),
                  ),
                ),
                const SizedBox(width: Space.sm),
                Pill(label, tone: tone),
                const SizedBox(width: 6),
                Text(
                  _query.isEmpty ? '${_lines.length}' : '${visible.length}/${_lines.length}',
                  style: SlashTheme.mono(size: 11, color: p.textFaint),
                ),
              ],
            ),
          ),
          if (_error != null || _state == _Stream.ended) _StreamBanner(error: _error, onRestart: _start),
          if (_paused && _pending.isNotEmpty)
            Material(
              color: p.warning.withValues(alpha: 0.1),
              child: InkWell(
                onTap: _togglePause,
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 6),
                  child: Center(
                    child: Text(
                      '${_pending.length} new lines while paused — tap to resume',
                      style: TextStyle(fontSize: 12, color: p.warning),
                    ),
                  ),
                ),
              ),
            ),
          Expanded(
            child: Container(
              color: p.canvas,
              child: Stack(
                children: [
                  if (visible.isEmpty)
                    Center(
                      child: _state == _Stream.connecting
                          ? LoadingState(label: 'Opening log stream…')
                          : Text(
                              _query.isEmpty ? 'No log output yet.' : 'No lines match "$_query".',
                              style: TextStyle(color: p.textFaint),
                            ),
                    )
                  else
                    SelectionArea(
                      child: Scrollbar(
                        controller: _scroll,
                        child: ListView.builder(
                          controller: _scroll,
                          padding: const EdgeInsets.fromLTRB(Space.md, Space.sm, Space.md, 72),
                          itemCount: visible.length + (_dropped > 0 && _query.isEmpty ? 1 : 0),
                          itemBuilder: (context, i) {
                            if (_dropped > 0 && _query.isEmpty) {
                              if (i == 0) {
                                return Padding(
                                  padding: const EdgeInsets.only(bottom: 4),
                                  child: Text(
                                    '… $_dropped older lines dropped (keeping the last $_cap)',
                                    style: SlashTheme.mono(size: 11, color: p.textFaint),
                                  ),
                                );
                              }
                              i -= 1;
                            }
                            return _LogLine(line: visible[i], query: _query);
                          },
                        ),
                      ),
                    ),
                  if (!_follow && visible.isNotEmpty)
                    Positioned(
                      bottom: Space.lg,
                      left: 0,
                      right: 0,
                      child: Center(
                        child: FilledButton.icon(
                          onPressed: () {
                            setState(() => _follow = true);
                            _jumpToEnd(animate: true);
                          },
                          style: FilledButton.styleFrom(
                            shape: const StadiumBorder(),
                            padding: const EdgeInsets.symmetric(horizontal: Space.lg),
                          ),
                          icon: const Icon(Icons.arrow_downward_rounded, size: 16),
                          label: const Text('Jump to latest'),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _StreamBanner extends StatelessWidget {
  const _StreamBanner({required this.error, required this.onRestart});

  final String? error;
  final VoidCallback onRestart;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final c = error == null ? p.textMuted : p.danger;
    return Container(
      color: c.withValues(alpha: 0.08),
      padding: const EdgeInsets.fromLTRB(Space.md, 4, Space.xs, 4),
      child: Row(
        children: [
          Icon(error == null ? Icons.stop_circle_outlined : Icons.error_outline_rounded, size: 16, color: c),
          const SizedBox(width: Space.sm),
          Expanded(
            child: Text(
              error ?? 'Stream ended.',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12.5, color: c),
            ),
          ),
          TextButton(onPressed: onRestart, child: const Text('Restart')),
        ],
      ),
    );
  }
}

class _LogLine extends StatelessWidget {
  const _LogLine({required this.line, required this.query});

  final String line;
  final String query;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final color = switch (detectLogLevel(line)) {
      LogLevel.error => p.danger,
      LogLevel.warn => p.warning,
      LogLevel.info => p.text,
      LogLevel.debug => p.textFaint,
      LogLevel.plain => p.textMuted,
    };
    final base = SlashTheme.mono(size: 12, color: color).copyWith(height: 1.4);
    final matches = findMatches(line, query);
    if (matches.isEmpty) return Text(line, style: base);
    final spans = <TextSpan>[];
    var at = 0;
    for (final (start, end) in matches) {
      if (start > at) spans.add(TextSpan(text: line.substring(at, start)));
      spans.add(
        TextSpan(
          text: line.substring(start, end),
          style: TextStyle(
            backgroundColor: p.warning.withValues(alpha: 0.35),
            color: p.text,
            fontWeight: FontWeight.w700,
          ),
        ),
      );
      at = end;
    }
    if (at < line.length) spans.add(TextSpan(text: line.substring(at)));
    return Text.rich(TextSpan(style: base, children: spans));
  }
}

class _Explanation extends StatelessWidget {
  const _Explanation({required this.answer, required this.lineCount});

  final Future<String> answer;
  final int lineCount;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return FutureBuilder<String>(
      future: answer,
      builder: (context, snap) {
        if (snap.connectionState != ConnectionState.done) {
          return Padding(
            padding: const EdgeInsets.all(Space.xxl),
            child: LoadingState(label: 'Reading the last $lineCount lines…'),
          );
        }
        if (snap.hasError) {
          return Padding(
            padding: const EdgeInsets.all(Space.lg),
            child: Text(
              '${snap.error is LlmException ? (snap.error! as LlmException).message : snap.error}',
              style: TextStyle(color: p.danger),
            ),
          );
        }
        final text = snap.data ?? '';
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(Space.lg, 0, Space.lg, Space.md),
                child: MarkdownView(text),
              ),
            ),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: Space.md, vertical: Space.sm),
              decoration: BoxDecoration(
                border: Border(top: BorderSide(color: p.border)),
              ),
              child: Row(
                children: [
                  Text('Based on the last $lineCount lines', style: TextStyle(fontSize: 12, color: p.textFaint)),
                  const Spacer(),
                  TextButton.icon(
                    onPressed: () => copyToClipboard(context, text),
                    icon: const Icon(Icons.copy_rounded, size: 16),
                    label: const Text('Copy'),
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}
