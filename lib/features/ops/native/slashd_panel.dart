import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../design/design.dart';
import '../../../ops/models.dart';
import '../../../ops/ops_state.dart';
import '../../../ops/slashd/slashd_client.dart';
import '../../../ops/slashd/slashd_state.dart';

String _bytes(num b) {
  const units = ['B', 'K', 'M', 'G', 'T'];
  var v = b.toDouble();
  var i = 0;
  while (v >= 1024 && i < units.length - 1) {
    v /= 1024;
    i++;
  }
  return '${v.toStringAsFixed(v >= 100 || i == 0 ? 0 : 1)}${units[i]}';
}

double _num(Object? v) => v is num ? v.toDouble() : 0;

/// Which part of the native panel to show.
enum SlashdView { live, changes }

/// The native side of a server: slashd install, live metrics at one-second
/// resolution and a day of history ([SlashdView.live]), or what changed
/// ([SlashdView.changes]).
class SlashdPanel extends ConsumerWidget {
  const SlashdPanel({super.key, required this.server, this.view = SlashdView.live});

  final ServerProfile server;
  final SlashdView view;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final handle = ref.watch(slashdProvider(server.id));
    final bundled = ref.watch(bundledSlashdVersionProvider).value;
    return handle.when(
      loading: () => const Padding(padding: EdgeInsets.all(Space.lg), child: LinearProgressIndicator(minHeight: 1)),
      error: (e, _) => _Install(server: server, error: '$e', bundled: bundled),
      data: (h) => h == null
          ? _Install(server: server, bundled: bundled)
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: switch (view) {
                SlashdView.live => [
                  if (bundled != null && bundled != h.hello.version) _Install(server: server, bundled: bundled, update: h.hello.version),
                  _Live(handle: h),
                  _History(handle: h),
                ],
                SlashdView.changes => [_Timeline(handle: h)],
              },
            ),
    );
  }
}

/// Install (or update) button for slashd, for screens that need it.
class SlashdInstallButton extends ConsumerStatefulWidget {
  const SlashdInstallButton({super.key, required this.server, this.label = 'Install slashd'});

  final ServerProfile server;
  final String label;

  @override
  ConsumerState<SlashdInstallButton> createState() => _SlashdInstallButtonState();
}

class _SlashdInstallButtonState extends ConsumerState<SlashdInstallButton> {
  bool _busy = false;

  Future<void> _install() async {
    setState(() => _busy = true);
    try {
      final v = await installSlashd(ref.read(sshPoolProvider), widget.server.id);
      if (mounted) showToast(context, 'slashd $v running on ${widget.server.name}', tone: Tone.success);
    } on Object catch (e) {
      if (mounted) showToast(context, '$e', tone: Tone.danger);
    } finally {
      ref.invalidate(slashdProvider(widget.server.id));
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final bundled = ref.watch(bundledSlashdVersionProvider).value;
    return FilledButton(
      onPressed: _busy || bundled == null ? null : _install,
      child: Text(_busy ? 'Installing…' : bundled == null ? 'Not bundled in this build' : widget.label),
    );
  }
}

class _Install extends ConsumerStatefulWidget {
  const _Install({required this.server, this.error, this.bundled, this.update});

  final ServerProfile server;
  final String? error;
  final String? bundled;

  /// Installed version, when this is an update prompt.
  final String? update;

  @override
  ConsumerState<_Install> createState() => _InstallState();
}

class _InstallState extends ConsumerState<_Install> {
  bool _busy = false;
  String? _message;

  Future<void> _install() async {
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      final v = await installSlashd(ref.read(sshPoolProvider), widget.server.id);
      if (mounted) showToast(context, 'slashd $v running on ${widget.server.name}', tone: Tone.success);
    } on Object catch (e) {
      if (mounted) setState(() => _message = '$e');
    } finally {
      ref.invalidate(slashdProvider(widget.server.id));
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final update = widget.update;
    return Padding(
      padding: const EdgeInsets.only(top: Space.sm),
      child: Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: p.surface,
          border: Border.all(color: update == null ? p.accent : p.border),
          borderRadius: const BorderRadius.all(Radii.lg),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                const Pill('native', tone: Tone.accent, solid: true),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    update == null ? 'Install slashd on ${widget.server.name}' : 'slashd ${widget.bundled} is available (running $update)',
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                ),
              ],
            ),
            if (update == null) ...[
              const SizedBox(height: 8),
              Text(
                'Live one-second metrics, 7 days of history and a timeline of what changed. A ~1 MB daemon '
                'that runs as ${widget.server.username} and opens no ports.',
                style: TextStyle(color: p.textMuted, fontSize: 13, height: 1.45),
              ),
            ],
            if (_message ?? widget.error case final m?) ...[
              const SizedBox(height: 8),
              Text(m, style: SlashTheme.mono(size: 11.5, color: p.danger)),
            ],
            const SizedBox(height: 12),
            FilledButton(
              onPressed: _busy || widget.bundled == null ? null : _install,
              child: Text(_busy ? 'Installing…' : widget.bundled == null ? 'Not bundled in this build' : (update == null ? 'Install' : 'Update')),
            ),
          ],
        ),
      ),
    );
  }
}

class _Live extends StatefulWidget {
  const _Live({required this.handle});

  final SlashdHandle handle;

  @override
  State<_Live> createState() => _LiveState();
}

class _LiveState extends State<_Live> {
  StreamSubscription<Object?>? _sub;
  Map<String, dynamic>? _snap;
  final _cpu = <double>[];
  final _rx = <double>[];
  final _tx = <double>[];

  @override
  void initState() {
    super.initState();
    _sub = widget.handle.client.stream('metrics.stream', {'interval_ms': 1000}).listen((e) {
      if (e is! Map<String, dynamic> || !mounted) return;
      final cpu = e['cpu'] as Map<String, dynamic>?;
      final net = (e['net'] as List? ?? const []).whereType<Map<String, dynamic>>();
      setState(() {
        _snap = e;
        _push(_cpu, _num(cpu?['total_pct']));
        _push(_rx, net.fold(0.0, (a, n) => a + _num(n['rx_bps'])));
        _push(_tx, net.fold(0.0, (a, n) => a + _num(n['tx_bps'])));
      });
    }, onError: (Object _) {});
  }

  static void _push(List<double> l, double v) {
    l.add(v);
    if (l.length > 90) l.removeAt(0);
  }

  @override
  void dispose() {
    unawaited(_sub?.cancel());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final s = _snap;
    final cpu = s?['cpu'] as Map<String, dynamic>?;
    final mem = s?['mem'] as Map<String, dynamic>?;
    final cores = (cpu?['per_core_pct'] as List? ?? const []).map(_num).toList();
    final memPct = mem == null || _num(mem['total']) == 0 ? 0.0 : 100 * _num(mem['used']) / _num(mem['total']);
    // Scale to recent use so a quiet server still draws a readable line, in steps of 10%.
    final peak = _cpu.isEmpty ? 0.0 : _cpu.reduce(math.max);
    final scale = (((math.max(peak * 1.25, 20)) / 10).ceil() * 10).clamp(20, 100).toDouble();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TabBarRow(
          leading: StatusDot(tone: s == null ? Tone.neutral : Tone.success, pulse: true),
          summary: s == null ? 'connecting to slashd' : 'streaming every second',
        ),
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(color: p.surface, border: Border.all(color: p.border), borderRadius: const BorderRadius.all(Radii.lg)),
          child: s == null
              ? const LinearProgressIndicator(minHeight: 1)
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        _Big(label: 'cpu', value: '${_num(cpu?['total_pct']).round()}%', warn: _num(cpu?['total_pct']) > 85),
                        _Big(label: 'mem', value: '${memPct.round()}%', warn: memPct > 90),
                        _Big(label: 'iowait', value: '${_num(cpu?['iowait_pct']).toStringAsFixed(1)}%', warn: _num(cpu?['iowait_pct']) > 20),
                        _Big(label: 'steal', value: '${_num(cpu?['steal_pct']).toStringAsFixed(1)}%', warn: _num(cpu?['steal_pct']) > 10),
                      ],
                    ),
                    const SizedBox(height: 10),
                    Stack(
                      children: [
                        Sparkline(values: _cpu, max: scale, height: 44, color: p.accent),
                        Positioned(
                          top: 0,
                          right: 0,
                          child: Text('${scale.round()}%', style: SlashTheme.mono(size: 10, color: p.textFaint)),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    // Per-core bars; a few cores get narrow bars rather than wide slabs.
                    SizedBox(
                      height: 24,
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.end,
                        children: [
                          for (final c in cores.take(64))
                            _coreBar(
                              p,
                              c,
                              width: cores.length <= 16 ? 8 : null,
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text('${cores.length} cores · load ${(s['load'] as List? ?? const []).map((l) => _num(l).toStringAsFixed(2)).join(' ')}',
                        style: SlashTheme.mono(size: 11, color: p.textFaint)),
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        Expanded(child: _Net(label: '↓ rx', values: _rx, color: p.info)),
                        const SizedBox(width: 12),
                        Expanded(child: _Net(label: '↑ tx', values: _tx, color: p.success)),
                      ],
                    ),
                    if ((s['top'] as List? ?? const []).isNotEmpty) ...[
                      const SizedBox(height: 12),
                      for (final t in (s['top'] as List).whereType<Map<String, dynamic>>().take(5))
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 2),
                          child: Row(
                            children: [
                              SizedBox(width: 48, child: Text('${_num(t['cpu_pct']).toStringAsFixed(0)}%', style: SlashTheme.mono(size: 11.5, color: p.accent))),
                              SizedBox(width: 52, child: Text(_bytes(_num(t['rss'])), style: SlashTheme.mono(size: 11.5, color: p.textFaint))),
                              Expanded(child: Text('${t['cmd']}', maxLines: 1, overflow: TextOverflow.ellipsis, style: SlashTheme.mono(size: 11.5, color: p.text))),
                            ],
                          ),
                        ),
                    ],
                  ],
                ),
        ),
      ],
    );
  }
}

Widget _coreBar(SlashPalette p, double c, {double? width}) {
  final bar = Padding(
    padding: EdgeInsets.only(right: width == null ? 2 : 4),
    child: AnimatedContainer(
      duration: const Duration(milliseconds: 400),
      width: width,
      height: 2 + 22 * (c.clamp(0, 100) / 100),
      decoration: BoxDecoration(
        color: c > 90 ? p.danger : (c > 60 ? p.warning : p.textMuted),
        borderRadius: const BorderRadius.all(Radius.circular(1)),
      ),
    ),
  );
  return width == null ? Expanded(child: bar) : bar;
}

class _Big extends StatelessWidget {
  const _Big({required this.label, required this.value, this.warn = false});

  final String label;
  final String value;
  final bool warn;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Expanded(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(value, style: SlashTheme.mono(size: 20, color: warn ? p.danger : p.text, weight: FontWeight.w500, height: 1.1)),
          const SizedBox(height: 2),
          Text(label.toUpperCase(), style: SlashTheme.label(p, size: 9.5, color: p.textFaint)),
        ],
      ),
    );
  }
}

class _Net extends StatelessWidget {
  const _Net({required this.label, required this.values, required this.color});

  final String label;
  final List<double> values;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('$label ${values.isEmpty ? '–' : '${_bytes(values.last)}/s'}', style: SlashTheme.mono(size: 11.5, color: p.textMuted)),
        const SizedBox(height: 4),
        SizedBox(height: 26, child: values.length > 1 ? Sparkline(values: values, height: 26, color: color) : const SizedBox.shrink()),
      ],
    );
  }
}

final _historyProvider = FutureProvider.autoDispose.family<List<Map<String, dynamic>>, SlashdHandle>((ref, h) async {
  final r = await h.client.callMap('metrics.history', {'minutes': 1440, 'max_points': 288});
  return (r['points'] as List? ?? const []).whereType<Map<String, dynamic>>().toList();
});

class _History extends ConsumerWidget {
  const _History({required this.handle});

  final SlashdHandle handle;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = context.palette;
    final points = ref.watch(_historyProvider(handle)).value ?? const [];
    if (points.length < 3) return const SizedBox.shrink();
    List<double> series(String k) => [for (final pt in points) _num(pt[k])];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionHeader('24h', trailing: Text('${points.length} min', style: SlashTheme.mono(size: 11.5, color: p.textFaint))),
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(color: p.surface, border: Border.all(color: p.border), borderRadius: const BorderRadius.all(Radii.lg)),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final (k, label, color) in [('cpu', 'CPU', p.accent), ('mem_pct', 'MEMORY', p.info), ('disk_pct', 'DISK /', p.warning)]) ...[
                Text(label, style: SlashTheme.label(p, size: 9.5, color: p.textFaint)),
                const SizedBox(height: 4),
                SizedBox(height: 36, child: Sparkline(values: series(k), max: 100, height: 36, color: color)),
                const SizedBox(height: 10),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

final _timelineProvider = FutureProvider.autoDispose.family<List<Map<String, dynamic>>, SlashdHandle>((ref, h) async {
  final r = await h.client.call('timeline', {'since_minutes': 1440}, const Duration(seconds: 90));
  final list = r is List ? r : (r is Map ? r['events'] as List? ?? const [] : const []);
  return list.whereType<Map<String, dynamic>>().toList().reversed.toList();
});

class _Timeline extends ConsumerWidget {
  const _Timeline({required this.handle});

  final SlashdHandle handle;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = context.palette;
    final events = ref.watch(_timelineProvider(handle));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TabBarRow(
          summary: 'last 24 hours',
          actions: [SectionLink('refresh', onTap: () => ref.invalidate(_timelineProvider(handle)))],
        ),
        events.when(
          loading: () => const LinearProgressIndicator(minHeight: 1),
          error: (e, _) => Text('$e', style: SlashTheme.mono(size: 11.5, color: p.danger)),
          data: (list) => list.isEmpty
              ? Text('No changes recorded in the last 24 hours.', style: TextStyle(color: p.textFaint))
              : DecoratedBox(
                  decoration: BoxDecoration(border: Border.all(color: p.border), borderRadius: const BorderRadius.all(Radii.lg)),
                  child: Column(
                    children: [
                      for (final (i, e) in list.take(40).indexed) ...[
                        if (i > 0) Divider(height: 1, color: p.border),
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              SizedBox(
                                width: 70,
                                child: Text(
                                  slashdClock(e['ts']),
                                  style: SlashTheme.mono(size: 11, color: p.textFaint, height: 1.4),
                                ),
                              ),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text.rich(
                                      TextSpan(children: [
                                        TextSpan(text: '${e['kind']}  ', style: SlashTheme.mono(size: 11, color: _kindColor(p, '${e['kind']}'))),
                                        TextSpan(text: '${e['title']}'),
                                      ]),
                                      style: const TextStyle(fontSize: 13, height: 1.35),
                                    ),
                                    if ('${e['detail'] ?? ''}'.isNotEmpty)
                                      Text('${e['detail']}', maxLines: 2, overflow: TextOverflow.ellipsis, style: TextStyle(color: p.textFaint, fontSize: 12)),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
        ),
      ],
    );
  }

  static Color _kindColor(SlashPalette p, String kind) => switch (kind) {
    'oom' || 'reboot' => p.danger,
    'deploy' || 'config_change' || 'slash' => p.accent,
    'login' => p.info,
    'package' => p.info,
    'service' || 'container' => p.warning,
    _ => p.textFaint,
  };
}
