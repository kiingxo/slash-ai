import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/routes.dart';
import '../../core/util/format.dart';
import '../../design/design.dart';
import '../../ops/alerts/alert_models.dart';
import '../../ops/alerts/alerts_state.dart';
import '../../ops/models.dart';
import '../../ops/ops_state.dart';
import '../../ops/parsers.dart' show safeName;
import '../agent/autopilot.dart';
import 'alerts_page.dart';
import 'ops_widgets.dart';

const _sheetPad = EdgeInsets.fromLTRB(Space.lg, Space.sm, Space.lg, Space.xl);

/// Label / value line in mono.
class _Fact extends StatelessWidget {
  const _Fact(this.label, this.value, {this.tone});

  final String label;
  final String value;
  final Tone? tone;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(width: 104, child: Text(label.toUpperCase(), style: SlashTheme.label(p, size: 10.5))),
          Expanded(
            child: Text(value, style: SlashTheme.mono(size: 12.5, color: tone?.color(p) ?? p.text, height: 1.35)),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Incident
// ---------------------------------------------------------------------------

Future<void> showIncidentSheet(BuildContext context, Incident incident) => showOpsSheet<void>(
  context,
  title: incident.title,
  builder: (_) => _IncidentSheet(incidentId: incident.id),
);

class _IncidentSheet extends ConsumerWidget {
  const _IncidentSheet({required this.incidentId});

  final String incidentId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final i = ref.watch(incidentsProvider).where((e) => e.id == incidentId).firstOrNull;
    if (i == null) return const Padding(padding: _sheetPad, child: Text('Removed.'));
    final serverId = i.serverId;
    return SingleChildScrollView(
      padding: _sheetPad,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Pill(i.severity.name, tone: severityTone(i.severity), solid: i.active && i.severity == Severity.critical),
              const SizedBox(width: Space.sm),
              Pill(
                i.active ? (i.acknowledged ? 'acknowledged' : 'open') : 'resolved',
                tone: i.active ? Tone.accent : Tone.success,
              ),
            ],
          ),
          const SizedBox(height: Space.md),
          _Fact('Server', i.serverName),
          _Fact('Detail', i.detail.isEmpty ? '-' : i.detail),
          if (i.value.isNotEmpty) _Fact('Value', i.value),
          _Fact('Fired', '${i.firedAt.toLocal()}'.split('.').first),
          if (i.resolvedAt != null) ...[
            _Fact('Resolved', '${i.resolvedAt!.toLocal()}'.split('.').first),
            _Fact('Lasted', formatDuration(i.resolvedAt!.difference(i.firedAt))),
          ],
          _Fact('Source', i.source == IncidentSource.watchdog ? 'server watchdog' : 'this phone'),
          _Fact('Notified', i.notified ? 'yes' : 'no (muted, cooldown or watchdog handles it)'),
          _Fact('Key', i.dedupKey),
          const SizedBox(height: Space.lg),
          Wrap(
            spacing: Space.sm,
            runSpacing: Space.sm,
            children: [
              if (i.active && !i.acknowledged)
                FilledButton(
                  onPressed: () => ref.read(incidentsProvider.notifier).acknowledge(i.id),
                  child: const Text('Acknowledge'),
                ),
              if (serverId != null)
                OutlinedButton.icon(
                  onPressed: () {
                    final id = investigateFromWidget(ref, i);
                    Navigator.pop(context);
                    context.go(Routes.agentSession(id));
                  },
                  icon: const Icon(Icons.auto_awesome_rounded, size: 18),
                  label: Text(ref.read(incidentSessionsProvider).containsKey(i.id) ? 'Investigation' : 'Investigate'),
                ),
              OutlinedButton.icon(
                onPressed: () {
                  final id = writePostmortemFromWidget(ref, i);
                  Navigator.pop(context);
                  context.go(Routes.agentSession(id));
                },
                icon: const Icon(Icons.description_outlined, size: 18),
                label: const Text('Postmortem'),
              ),
              if (serverId != null)
                OutlinedButton(
                  onPressed: () {
                    Navigator.pop(context);
                    context.go(Routes.server(serverId));
                  },
                  child: const Text('Open server'),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Rule editor
// ---------------------------------------------------------------------------

Future<void> showRuleEditor(BuildContext context, {AlertRule? rule, String? serverId}) => showOpsSheet<void>(
  context,
  title: rule == null || rule.id.isEmpty ? 'New rule' : 'Edit rule',
  builder: (_) => _RuleEditor(
    initial: rule ?? AlertRule(id: '', kind: AlertKind.disk, target: '/', threshold: 85, serverId: serverId),
  ),
);

class _RuleEditor extends ConsumerStatefulWidget {
  const _RuleEditor({required this.initial});

  final AlertRule initial;

  @override
  ConsumerState<_RuleEditor> createState() => _RuleEditorState();
}

class _RuleEditorState extends ConsumerState<_RuleEditor> {
  final _form = GlobalKey<FormState>();
  late AlertRule _r = widget.initial;
  late final _name = TextEditingController(text: _r.name);
  late final _target = TextEditingController(text: _r.target);
  late final _threshold = TextEditingController(text: _fmt(_r.threshold));
  late final _for = TextEditingController(text: '${_r.forMinutes}');
  late final _consecutive = TextEditingController(text: '${_r.consecutive}');
  late final _recover = TextEditingController(text: '${_r.recoverAfter}');
  late final _cooldown = TextEditingController(text: '${_r.cooldownMinutes}');
  late final _renotify = TextEditingController(text: '${_r.renotifyMinutes}');
  late final _status = TextEditingController(text: _r.expectStatus == 0 ? '' : '${_r.expectStatus}');
  late final _body = TextEditingController(text: _r.bodyContains);
  late final _latency = TextEditingController(text: _r.maxLatencyMs == 0 ? '' : '${_r.maxLatencyMs}');

  bool get _isNew => widget.initial.id.isEmpty;

  static String _fmt(double v) => v == v.roundToDouble() ? '${v.toInt()}' : '$v';

  @override
  void dispose() {
    for (final c in [
      _name,
      _target,
      _threshold,
      _for,
      _consecutive,
      _recover,
      _cooldown,
      _renotify,
      _status,
      _body,
      _latency,
    ]) {
      c.dispose();
    }
    super.dispose();
  }

  void _applyPreset(AlertRule preset) {
    setState(() {
      _r = preset.copyWith(serverId: _r.serverId, clearServer: _r.serverId == null);
      _name.text = '';
      _target.text = preset.target;
      _threshold.text = _fmt(preset.threshold);
      _for.text = '${preset.forMinutes}';
      _consecutive.text = '${preset.consecutive}';
      _recover.text = '${preset.recoverAfter}';
      _cooldown.text = '${preset.cooldownMinutes}';
      _renotify.text = '${preset.renotifyMinutes}';
      _status.text = '';
      _body.text = '';
      _latency.text = '';
    });
  }

  int _int(TextEditingController c, [int d = 0]) => int.tryParse(c.text.trim()) ?? d;

  String? _targetError(String? v) {
    final t = (v ?? '').trim();
    switch (_r.kind) {
      case AlertKind.disk:
        return t.isEmpty || t.startsWith('/') ? null : 'An absolute mount path, e.g. /var';
      case AlertKind.service || AlertKind.container:
        return safeName.hasMatch(t) ? null : 'Letters, digits and . _ @ : - only';
      case AlertKind.http:
        final u = Uri.tryParse(t);
        return u != null && u.hasAuthority && (u.scheme == 'http' || u.scheme == 'https') ? null : 'A full http(s) URL';
      case AlertKind.tls || AlertKind.tcp:
        final ok = RegExp(r'^[A-Za-z0-9.-]+(:\d{1,5})?$').hasMatch(t);
        if (!ok) return 'host or host:port';
        if (_r.kind == AlertKind.tcp && !t.contains(':')) return 'Include the port, e.g. db.internal:5432';
        return null;
      default:
        return null;
    }
  }

  Future<void> _save() async {
    if (!_form.currentState!.validate()) return;
    final rule = _r.copyWith(
      name: _name.text.trim(),
      target: _target.text.trim(),
      threshold: double.tryParse(_threshold.text.trim()) ?? _r.threshold,
      forMinutes: _int(_for),
      consecutive: _int(_consecutive, 1).clamp(1, 100),
      recoverAfter: _int(_recover, 1).clamp(1, 100),
      cooldownMinutes: _int(_cooldown),
      renotifyMinutes: _int(_renotify),
      expectStatus: _int(_status),
      bodyContains: _body.text,
      maxLatencyMs: _int(_latency),
    );
    await ref.read(alertRulesProvider.notifier).upsert(rule);
    if (mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final servers = ref.watch(serversProvider);
    final kind = _r.kind;
    final number = [FilteringTextInputFormatter.allow(RegExp(r'[0-9.]'))];
    final digits = [FilteringTextInputFormatter.digitsOnly];
    Widget field(
      TextEditingController c,
      String label, {
      String? hint,
      String? Function(String?)? validator,
      List<TextInputFormatter>? fmt,
    }) => Padding(
      padding: const EdgeInsets.only(bottom: Space.md),
      child: TextFormField(
        controller: c,
        validator: validator,
        inputFormatters: fmt,
        keyboardType: fmt == null ? null : const TextInputType.numberWithOptions(decimal: true),
        decoration: InputDecoration(labelText: label, hintText: hint),
      ),
    );
    Widget row(List<Widget> children) => Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final (i, c) in children.indexed) ...[if (i > 0) const SizedBox(width: Space.sm), Expanded(child: c)],
      ],
    );

    final scopeItems = <DropdownMenuItem<String?>>[
      if (kind.isHostMetric || kind == AlertKind.unreachable)
        const DropdownMenuItem(value: null, child: Text('All servers')),
      if (kind == AlertKind.http) const DropdownMenuItem(value: null, child: Text('This phone (while open)')),
      for (final s in servers)
        DropdownMenuItem(
          value: s.id,
          child: Text(kind.isRemoteCheck ? 'From ${s.name}' : s.name, overflow: TextOverflow.ellipsis),
        ),
    ];
    final scopeValid = scopeItems.any((i) => i.value == _r.serverId);

    return Form(
      key: _form,
      child: SingleChildScrollView(
        padding: _sheetPad,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (_isNew) ...[
              SizedBox(
                height: kTouch,
                child: ListView(
                  scrollDirection: Axis.horizontal,
                  children: [
                    for (final preset in RulePreset.all)
                      Padding(
                        padding: const EdgeInsets.only(right: Space.sm),
                        child: ActionChip(label: Text(preset.label), onPressed: () => _applyPreset(preset.rule)),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: Space.md),
            ],
            DropdownButtonFormField<AlertKind>(
              key: ValueKey('kind-${kind.name}'),
              isExpanded: true,
              initialValue: kind,
              decoration: const InputDecoration(labelText: 'Check'),
              items: [
                for (final k in AlertKind.values)
                  if (k != AlertKind.watchdog) DropdownMenuItem(value: k, child: Text(k.label)),
              ],
              onChanged: (k) => setState(() => _r = _r.copyWith(kind: k)),
            ),
            const SizedBox(height: Space.md),
            DropdownButtonFormField<String?>(
              isExpanded: true,
              key: ValueKey('scope-${kind.name}'),
              initialValue: scopeValid ? _r.serverId : null,
              decoration: InputDecoration(labelText: kind.isRemoteCheck ? 'Checked from' : 'Server'),
              items: scopeItems,
              validator: (v) =>
                  (kind == AlertKind.tls || kind == AlertKind.tcp) && v == null ? 'Pick a server to run it' : null,
              onChanged: (v) =>
                  setState(() => _r = v == null ? _r.copyWith(clearServer: true) : _r.copyWith(serverId: v)),
            ),
            const SizedBox(height: Space.md),
            if (kind != AlertKind.cpu &&
                kind != AlertKind.memory &&
                kind != AlertKind.load &&
                kind != AlertKind.unreachable)
              field(
                _target,
                switch (kind) {
                  AlertKind.disk => 'Mount',
                  AlertKind.service => 'systemd unit',
                  AlertKind.container => 'Container name',
                  AlertKind.http => 'URL',
                  AlertKind.tls => 'Host[:port]',
                  _ => 'Host:port',
                },
                hint: switch (kind) {
                  AlertKind.disk => '/',
                  AlertKind.service => 'nginx',
                  AlertKind.container => 'api',
                  AlertKind.http => 'https://api.example.com/health',
                  AlertKind.tls => 'example.com',
                  _ => 'db.internal:5432',
                },
                validator: _targetError,
              ),
            if (kind.isThreshold || kind == AlertKind.tls)
              field(
                _threshold,
                switch (kind) {
                  AlertKind.tls => 'Alert when fewer days left than',
                  AlertKind.load => 'Load above',
                  _ => 'Percent above',
                },
                fmt: number,
                validator: (v) => double.tryParse(v?.trim() ?? '') == null ? 'A number' : null,
              ),
            if (kind == AlertKind.http) ...[
              row([
                field(_status, 'Expect status', hint: '2xx/3xx', fmt: digits),
                field(_latency, 'Max latency ms', hint: 'none', fmt: digits),
              ]),
              field(_body, 'Body contains', hint: 'optional'),
            ],
            row([
              field(_for, 'For minutes', fmt: digits),
              field(_consecutive, 'Bad samples', fmt: digits),
              field(_recover, 'Good to clear', fmt: digits),
            ]),
            row([
              field(_cooldown, 'Cooldown min', fmt: digits),
              field(_renotify, 'Repeat every min', hint: '0 = never', fmt: digits),
            ]),
            Text('SEVERITY', style: SlashTheme.label(p, size: 10.5)),
            const SizedBox(height: Space.sm),
            SegmentedButton<Severity>(
              showSelectedIcon: false,
              segments: [for (final s in Severity.values) ButtonSegment(value: s, label: Text(s.name))],
              selected: {_r.severity},
              onSelectionChanged: (v) => setState(() => _r = _r.copyWith(severity: v.first)),
            ),
            const SizedBox(height: Space.sm),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Notify when resolved'),
              value: _r.notifyResolved,
              onChanged: (v) => setState(() => _r = _r.copyWith(notifyResolved: v)),
            ),
            field(
              _name,
              'Name',
              hint: _r.copyWith(target: _target.text, threshold: double.tryParse(_threshold.text)).describe,
            ),
            Row(
              children: [
                if (!_isNew)
                  TextButton(
                    style: TextButton.styleFrom(foregroundColor: p.danger),
                    onPressed: () async {
                      await ref.read(alertRulesProvider.notifier).remove(_r.id);
                      if (context.mounted) Navigator.pop(context);
                    },
                    child: const Text('Delete'),
                  ),
                const Spacer(),
                FilledButton(onPressed: _save, child: Text(_isNew ? 'Add rule' : 'Save')),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Channel editor
// ---------------------------------------------------------------------------

Future<void> showChannelEditor(BuildContext context, {AlertChannel? channel}) => showOpsSheet<void>(
  context,
  title: channel == null ? 'New channel' : channel.name,
  builder: (_) => channel == null ? const _ChannelTypePicker() : _ChannelLoader(channel: channel),
);

class _ChannelTypePicker extends StatefulWidget {
  const _ChannelTypePicker();

  @override
  State<_ChannelTypePicker> createState() => _ChannelTypePickerState();
}

class _ChannelTypePickerState extends State<_ChannelTypePicker> {
  ChannelType? _type;

  @override
  Widget build(BuildContext context) {
    final type = _type;
    if (type != null) {
      return _ChannelEditor(
        initial: AlertChannel(id: '', type: type, name: type.label),
      );
    }
    final p = context.palette;
    return SingleChildScrollView(
      padding: _sheetPad,
      child: RuledList(
        children: [
          for (final t in ChannelType.values)
            InkWell(
              onTap: () => setState(() => _type = t),
              child: SizedBox(
                height: 52,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: Space.md),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(t.label, style: const TextStyle(fontWeight: FontWeight.w600)),
                      ),
                      Text(t.name.toUpperCase(), style: SlashTheme.label(p, size: 10)),
                      Icon(Icons.chevron_right_rounded, color: p.textFaint),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// Loads the channel's secrets from the vault before editing.
class _ChannelLoader extends ConsumerWidget {
  const _ChannelLoader({required this.channel});

  final AlertChannel channel;

  @override
  Widget build(BuildContext context, WidgetRef ref) => FutureBuilder<AlertChannel>(
    future: ref.read(alertChannelsProvider.notifier).withSecrets(channel),
    builder: (context, snap) => snap.hasData
        ? _ChannelEditor(initial: snap.data!)
        : const Padding(padding: _sheetPad, child: LinearProgressIndicator()),
  );
}

class _ChannelEditor extends ConsumerStatefulWidget {
  const _ChannelEditor({required this.initial});

  final AlertChannel initial;

  @override
  ConsumerState<_ChannelEditor> createState() => _ChannelEditorState();
}

class _ChannelEditorState extends ConsumerState<_ChannelEditor> {
  final _form = GlobalKey<FormState>();
  late final _name = TextEditingController(text: widget.initial.name);
  late final _fields = {
    for (final f in widget.initial.type.fields) f.key: TextEditingController(text: widget.initial.field(f.key)),
  };
  late Severity _min = widget.initial.minSeverity;
  late bool _enabled = widget.initial.enabled;
  bool _testing = false;
  String? _testResult;
  bool? _testOk;

  ChannelType get _type => widget.initial.type;

  @override
  void dispose() {
    _name.dispose();
    for (final c in _fields.values) {
      c.dispose();
    }
    super.dispose();
  }

  AlertChannel _current() => widget.initial.copyWith(
    name: _name.text.trim().isEmpty ? _type.label : _name.text.trim(),
    enabled: _enabled,
    minSeverity: _min,
    fields: {for (final e in _fields.entries) e.key: e.value.text.trim()},
  );

  Future<void> _test() async {
    if (!_form.currentState!.validate()) return;
    setState(() {
      _testing = true;
      _testResult = null;
    });
    final r = await ref.read(alertChannelsProvider.notifier).sendTest(_current());
    if (!mounted) return;
    setState(() {
      _testing = false;
      _testOk = r.ok;
      _testResult = r.ok ? 'Delivered (${r.summary})' : r.summary;
    });
  }

  Future<void> _save() async {
    if (!_form.currentState!.validate()) return;
    await ref.read(alertChannelsProvider.notifier).upsert(_current());
    if (mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final isNew = widget.initial.id.isEmpty;
    return Form(
      key: _form,
      child: SingleChildScrollView(
        padding: _sheetPad,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(_type.label.toUpperCase(), style: SlashTheme.label(p)),
            const SizedBox(height: Space.md),
            TextFormField(
              controller: _name,
              decoration: const InputDecoration(labelText: 'Name'),
            ),
            const SizedBox(height: Space.md),
            for (final f in _type.fields) ...[
              TextFormField(
                controller: _fields[f.key],
                minLines: f.multiline ? 2 : 1,
                maxLines: f.multiline ? 5 : 1,
                autocorrect: false,
                enableSuggestions: false,
                style: SlashTheme.mono(size: 13, color: p.text),
                decoration: InputDecoration(labelText: f.label, hintText: f.hint),
                validator: (v) => f.validate(_type, v ?? ''),
              ),
              const SizedBox(height: Space.md),
            ],
            if (_type == ChannelType.teams)
              Padding(
                padding: const EdgeInsets.only(bottom: Space.md),
                child: Text(
                  'In Teams: channel > Workflows > "Post to a channel when a webhook request is received". '
                  'Office 365 connector URLs no longer work.',
                  style: TextStyle(fontSize: 12, color: p.textFaint, height: 1.4),
                ),
              ),
            Text('MINIMUM SEVERITY', style: SlashTheme.label(p, size: 10.5)),
            const SizedBox(height: Space.sm),
            SegmentedButton<Severity>(
              showSelectedIcon: false,
              segments: [for (final s in Severity.values) ButtonSegment(value: s, label: Text(s.name))],
              selected: {_min},
              onSelectionChanged: (v) => setState(() => _min = v.first),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Enabled'),
              value: _enabled,
              onChanged: (v) => setState(() => _enabled = v),
            ),
            Text(
              'Stored in the device keychain. Installing a watchdog copies it to the server (chmod 600).',
              style: TextStyle(fontSize: 12, color: p.textFaint, height: 1.4),
            ),
            if (_testResult != null) ...[
              const SizedBox(height: Space.md),
              Text(_testResult!, style: SlashTheme.mono(size: 12, color: _testOk == true ? p.success : p.danger)),
            ],
            const SizedBox(height: Space.lg),
            Row(
              children: [
                if (!isNew)
                  TextButton(
                    style: TextButton.styleFrom(foregroundColor: p.danger),
                    onPressed: () async {
                      await ref.read(alertChannelsProvider.notifier).remove(widget.initial.id);
                      if (context.mounted) Navigator.pop(context);
                    },
                    child: const Text('Delete'),
                  ),
                const Spacer(),
                OutlinedButton(
                  onPressed: _testing ? null : _test,
                  child: _testing
                      ? const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Text('Send test'),
                ),
                const SizedBox(width: Space.sm),
                FilledButton(onPressed: _save, child: Text(isNew ? 'Add' : 'Save')),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Watchdog
// ---------------------------------------------------------------------------

Future<void> showWatchdogSheet(BuildContext context, ServerProfile server) => showOpsSheet<void>(
  context,
  title: 'Watchdog · ${server.name}',
  builder: (_) => _WatchdogSheet(server: server),
);

class _WatchdogSheet extends ConsumerStatefulWidget {
  const _WatchdogSheet({required this.server});

  final ServerProfile server;

  @override
  ConsumerState<_WatchdogSheet> createState() => _WatchdogSheetState();
}

class _WatchdogSheetState extends ConsumerState<_WatchdogSheet> {
  final _heartbeat = TextEditingController();
  bool _busy = false;
  String? _output;

  String get _id => widget.server.id;

  @override
  void initState() {
    super.initState();
    unawaited(
      ref.read(watchdogControllerProvider).heartbeatUrl(_id).then((v) {
        if (mounted && v != null) _heartbeat.text = v;
      }),
    );
  }

  @override
  void dispose() {
    _heartbeat.dispose();
    super.dispose();
  }

  Future<void> _run(String label, Future<String?> Function() action) async {
    setState(() {
      _busy = true;
      _output = null;
    });
    try {
      final out = await action();
      if (mounted && out != null) setState(() => _output = out);
    } catch (e) {
      if (mounted) showToast(context, '$e', tone: Tone.danger);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _install(bool update) async {
    final channels = ref.read(alertChannelsProvider).where((c) => c.enabled).length;
    final ok = await confirm(
      context,
      title: update ? 'Update watchdog?' : 'Install watchdog?',
      message:
          'Writes ~/.slash/watchdog on ${widget.server.endpoint}, schedules it every minute '
          '(systemd user timer, else crontab) and copies $channels channel secret${channels == 1 ? '' : 's'} '
          'into a chmod 600 config.',
      confirmLabel: update ? 'Update' : 'Install',
    );
    if (!ok || !mounted) return;
    final heartbeat = _heartbeat.text.trim();
    await ref.read(watchdogControllerProvider).setHeartbeatUrl(_id, heartbeat.isEmpty ? null : heartbeat);
    await _run('install', () async {
      final scheduler = await ref.read(watchdogControllerProvider).install(_id);
      if (mounted) showToast(context, 'Watchdog running via $scheduler', tone: Tone.success);
      return null;
    });
  }

  Future<void> _uninstall() async {
    final ok = await confirm(
      context,
      title: 'Uninstall watchdog?',
      message: 'Removes the timer or cron entry and ~/.slash/watchdog, including its state and logs.',
      confirmLabel: 'Uninstall',
      destructive: true,
    );
    if (!ok || !mounted) return;
    await _run('uninstall', () async {
      await ref.read(watchdogControllerProvider).uninstall(_id);
      return null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final status = ref.watch(watchdogStatusProvider(_id));
    final record = ref.watch(alertSettingsProvider.select((s) => s.watchdogs[_id]));
    final fingerprint = ref.watch(watchdogFingerprintProvider(_id)).value;
    final maintenance = ref.watch(alertSettingsProvider.select((s) => s.maintenance[_id]));
    final now = DateTime.now();
    final inMaintenance = maintenance != null && maintenance.isAfter(now);
    final s = status.value;
    final installed = s?.installed ?? record != null;
    final outdated = installed && fingerprint != null && s?.fingerprint != null && s!.fingerprint != fingerprint;

    return SingleChildScrollView(
      padding: _sheetPad,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (status.isLoading) const LinearProgressIndicator(),
          if (status.hasError)
            Text('Could not read status: ${status.error}', style: TextStyle(color: p.danger, fontSize: 12.5)),
          if (s != null) ...[
            _Fact(
              'Status',
              s.installed ? (s.stale ? 'installed, not running' : 'running') : 'not installed',
              tone: !s.installed ? Tone.neutral : (s.stale ? Tone.danger : Tone.success),
            ),
            if (s.installed) ...[
              _Fact(
                'Version',
                'v${s.version ?? '?'}${outdated ? ' · rules or channels changed' : ''}',
                tone: outdated ? Tone.warning : null,
              ),
              _Fact('Scheduler', s.scheduler),
              _Fact('Last run', s.lastRun == null ? 'never' : '${timeAgo(s.lastRun, now: s.serverNow)} ago'),
              _Fact('Firing', '${s.firing}', tone: s.firing > 0 ? Tone.danger : null),
              _Fact('Channels', '${s.channels}${s.hasCurl ? '' : ' · no curl, using wget'}'),
              _Fact('Heartbeat', s.heartbeat ? 'on' : 'off'),
            ],
          ],
          if (s != null && s.rules.isNotEmpty) ...[
            const SectionHeader('rules on server'),
            RuledList(
              children: [
                for (final r in s.rules)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: Space.md, vertical: Space.sm),
                    child: Row(
                      children: [
                        SizedBox(
                          width: 64,
                          child: Align(
                            alignment: Alignment.centerLeft,
                            child: Pill(
                              r.firing ? 'firing' : 'ok',
                              tone: r.firing ? severityTone(r.severity) : Tone.success,
                            ),
                          ),
                        ),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                r.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontWeight: FontWeight.w600),
                              ),
                              Text(
                                r.detail,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: SlashTheme.mono(size: 11, color: p.textFaint, height: 1.3),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ],
          const SectionHeader('heartbeat'),
          TextField(
            controller: _heartbeat,
            autocorrect: false,
            style: SlashTheme.mono(size: 13, color: p.text),
            decoration: const InputDecoration(
              labelText: 'Ping URL (optional)',
              hintText: 'https://hc-ping.com/…',
              helperText: 'Pinged every run; your monitor alerts when pings stop.',
            ),
          ),
          const SectionHeader('maintenance'),
          Wrap(
            spacing: Space.sm,
            runSpacing: Space.sm,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (inMaintenance)
                Pill('until ${TimeOfDay.fromDateTime(maintenance).format(context)}', tone: Tone.accent),
              for (final h in const [1, 4, 24])
                OutlinedButton(
                  onPressed: () =>
                      ref.read(alertSettingsProvider.notifier).setMaintenance(_id, now.add(Duration(hours: h))),
                  child: Text('${h}h'),
                ),
              if (inMaintenance)
                TextButton(
                  onPressed: () => ref.read(alertSettingsProvider.notifier).setMaintenance(_id, null),
                  child: const Text('End'),
                ),
            ],
          ),
          if (_output != null) ...[
            const SizedBox(height: Space.lg),
            CodeBlock(code: _output!, label: 'watchdog.sh --test', maxHeight: 220),
          ],
          if (s != null && s.log.isNotEmpty) ...[
            const SectionHeader('log'),
            CodeBlock(code: s.log.join('\n'), maxHeight: 200),
          ],
          const SizedBox(height: Space.lg),
          Wrap(
            spacing: Space.sm,
            runSpacing: Space.sm,
            alignment: WrapAlignment.end,
            children: [
              OutlinedButton(
                onPressed: _busy ? null : () => ref.invalidate(watchdogStatusProvider(_id)),
                child: const Text('Refresh'),
              ),
              if (installed) ...[
                OutlinedButton(
                  onPressed: _busy
                      ? null
                      : () => _run('test', () async => (await ref.read(watchdogControllerProvider).test(_id)).combined),
                  child: const Text('Send test'),
                ),
                OutlinedButton(
                  style: OutlinedButton.styleFrom(foregroundColor: p.danger),
                  onPressed: _busy ? null : _uninstall,
                  child: const Text('Uninstall'),
                ),
              ],
              FilledButton(
                onPressed: _busy ? null : () => _install(installed),
                child: _busy
                    ? SizedBox.square(
                        dimension: 16,
                        child: CircularProgressIndicator(strokeWidth: 2, color: p.onAccent),
                      )
                    : Text(installed ? 'Update' : 'Install'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
