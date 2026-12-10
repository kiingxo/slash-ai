import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../design/design.dart';
import '../../ops/models.dart';
import '../../ops/ops_state.dart';
import '../../ops/ssh_service.dart';
import 'ops_logic.dart';
import 'ops_widgets.dart';

/// Opens the add/edit server form. Returns the saved server.
Future<ServerProfile?> showServerForm(BuildContext context, {ServerProfile? server}) => showOpsSheet<ServerProfile>(
  context,
  title: server == null ? 'Add server' : 'Edit ${server.name}',
  dismissible: false,
  builder: (_) => ServerForm(server: server),
);

/// Confirms and removes a saved server.
Future<bool> deleteServer(BuildContext context, WidgetRef ref, ServerProfile server) async {
  final ok = await confirm(
    context,
    title: 'Remove ${server.name}?',
    message:
        'Slash forgets ${server.endpoint} and deletes its saved credentials from this '
        'device. Nothing changes on the server itself.',
    confirmLabel: 'Remove',
    destructive: true,
  );
  if (!ok) return false;
  await ref.read(serversProvider.notifier).remove(server.id);
  if (context.mounted) showToast(context, 'Removed ${server.name}', tone: Tone.success);
  return true;
}

/// Confirms and clears the pinned host key so the next connect asks again.
Future<void> resetHostKey(BuildContext context, WidgetRef ref, ServerProfile server) async {
  if (server.hostKey == null) {
    showToast(context, 'No host key is pinned for ${server.name} yet.');
    return;
  }
  final ok = await confirm(
    context,
    title: 'Reset trusted host key?',
    message:
        'Pinned fingerprint:\n${server.hostKey}\n\n'
        'Only do this if you rebuilt or re-keyed the server. On the next connection '
        'Slash will show the new fingerprint and ask you to trust it.',
    confirmLabel: 'Reset key',
    destructive: true,
  );
  if (!ok) return;
  await ref.read(serversProvider.notifier).pinHostKey(server.id, null);
  ref.read(sshPoolProvider).drop(server.id);
  if (context.mounted) showToast(context, 'Host key reset for ${server.name}', tone: Tone.success);
}

class ServerForm extends ConsumerStatefulWidget {
  const ServerForm({super.key, this.server});

  final ServerProfile? server;

  @override
  ConsumerState<ServerForm> createState() => _ServerFormState();
}

enum _TestState { idle, running, ok, failed }

class _ServerFormState extends ConsumerState<ServerForm> {
  final _form = GlobalKey<FormState>();
  late final _name = TextEditingController(text: widget.server?.name);
  late final _host = TextEditingController(text: widget.server?.host);
  late final _port = TextEditingController(text: '${widget.server?.port ?? 22}');
  late final _user = TextEditingController(text: widget.server?.username ?? 'root');
  late final _tags = TextEditingController(text: widget.server?.tags.join(', '));
  final _key = TextEditingController();
  final _passphrase = TextEditingController();
  final _password = TextEditingController();
  late SshAuth _auth = widget.server?.auth ?? SshAuth.key;
  bool _obscure = true;
  bool _saving = false;
  _TestState _test = _TestState.idle;
  String? _testMessage;

  /// Fingerprint accepted during "Test connection", pinned on save.
  String? _testedHostKey;

  bool get _editing => widget.server != null;

  /// A secret must be entered for new servers or when switching auth type.
  bool get _secretRequired => !_editing || widget.server!.auth != _auth;

  @override
  void dispose() {
    for (final c in [_name, _host, _port, _user, _tags, _key, _passphrase, _password]) {
      c.dispose();
    }
    super.dispose();
  }

  bool _sameEndpoint() {
    final s = widget.server;
    return s != null && s.host == _host.text.trim() && s.port == int.tryParse(_port.text.trim());
  }

  ServerProfile _profile({String? hostKey}) => ServerProfile(
    id: widget.server?.id ?? '',
    name: _name.text.trim(),
    host: _host.text.trim(),
    port: int.parse(_port.text.trim()),
    username: _user.text.trim(),
    auth: _auth,
    tags: parseTags(_tags.text),
    hostKey: hostKey ?? _testedHostKey ?? (_sameEndpoint() ? widget.server!.hostKey : null),
  );

  Future<SshSecret> _secret() async {
    final typed = _auth == SshAuth.password ? _password.text : _key.text.trim();
    if (typed.isEmpty && _editing && !_secretRequired) {
      return ref.read(serversProvider.notifier).secret(widget.server!);
    }
    return _auth == SshAuth.password
        ? SshSecret(password: _password.text)
        : SshSecret(privateKey: _key.text.trim(), passphrase: _passphrase.text);
  }

  Future<void> _testConnection() async {
    if (!_form.currentState!.validate()) return;
    setState(() {
      _test = _TestState.running;
      _testMessage = null;
    });
    SshConnection? conn;
    try {
      final profile = _profile();
      conn = await SshConnection.open(
        profile,
        await _secret(),
        trust: (s, fp) async {
          final prompt = ref.read(hostKeyPromptProvider).handler;
          return prompt == null ? false : prompt(s, fp);
        },
        onPinned: (fp) => _testedHostKey = fp,
      );
      final snap = await conn.snapshot();
      if (!mounted) return;
      setState(() {
        _test = _TestState.ok;
        _testMessage = '${snap.hostname} · ${snap.os} · up ${snap.uptime.replaceFirst('up ', '')}';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _test = _TestState.failed;
        _testMessage = '$e';
      });
    } finally {
      conn?.close();
    }
  }

  Future<void> _save() async {
    if (!_form.currentState!.validate()) return;
    setState(() => _saving = true);
    final typedSecret = _auth == SshAuth.password ? _password.text : _key.text.trim();
    final hasSecret = typedSecret.isNotEmpty;
    try {
      final saved = await ref
          .read(serversProvider.notifier)
          .upsert(
            _profile(),
            password: _auth == SshAuth.password && hasSecret ? _password.text : null,
            privateKey: _auth == SshAuth.key && hasSecret ? _key.text.trim() : null,
            passphrase: _auth == SshAuth.key && hasSecret ? _passphrase.text : null,
          );
      if (mounted) Navigator.pop(context, saved);
    } catch (e) {
      if (mounted) {
        setState(() => _saving = false);
        showToast(context, 'Could not save: $e', tone: Tone.danger);
      }
    }
  }

  Future<void> _pasteKey() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text?.trim();
    if (text == null || text.isEmpty) {
      if (mounted) showToast(context, 'Clipboard is empty');
      return;
    }
    _key.text = text;
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final keep = _editing && !_secretRequired;
    return Form(
      key: _form,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Flexible(
            child: ListView(
              shrinkWrap: true,
              padding: const EdgeInsets.fromLTRB(Space.lg, Space.sm, Space.lg, Space.lg),
              children: [
                TextFormField(
                  controller: _name,
                  autofocus: !_editing,
                  textInputAction: TextInputAction.next,
                  decoration: const InputDecoration(labelText: 'Name', hintText: 'api-prod'),
                  validator: ServerFormRules.name,
                ),
                const SizedBox(height: Space.md),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      flex: 3,
                      child: TextFormField(
                        controller: _host,
                        keyboardType: TextInputType.url,
                        autocorrect: false,
                        textInputAction: TextInputAction.next,
                        decoration: const InputDecoration(
                          labelText: 'Host',
                          hintText: '203.0.113.10 or host.example.com',
                        ),
                        validator: ServerFormRules.host,
                      ),
                    ),
                    const SizedBox(width: Space.sm),
                    SizedBox(
                      width: 92,
                      child: TextFormField(
                        controller: _port,
                        keyboardType: TextInputType.number,
                        inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                        textInputAction: TextInputAction.next,
                        decoration: const InputDecoration(labelText: 'Port'),
                        validator: ServerFormRules.port,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: Space.md),
                TextFormField(
                  controller: _user,
                  autocorrect: false,
                  textInputAction: TextInputAction.next,
                  decoration: const InputDecoration(labelText: 'Username'),
                  validator: ServerFormRules.username,
                ),
                const SizedBox(height: Space.lg),
                SegmentedButton<SshAuth>(
                  segments: const [
                    ButtonSegment(value: SshAuth.key, label: Text('SSH key'), icon: Icon(Icons.key_rounded)),
                    ButtonSegment(value: SshAuth.password, label: Text('Password'), icon: Icon(Icons.password_rounded)),
                  ],
                  selected: {_auth},
                  onSelectionChanged: (s) => setState(() => _auth = s.first),
                ),
                const SizedBox(height: Space.md),
                if (_auth == SshAuth.key) ...[
                  TextFormField(
                    controller: _key,
                    minLines: 4,
                    maxLines: 8,
                    autocorrect: false,
                    enableSuggestions: false,
                    style: SlashTheme.mono(size: 11.5, color: p.text),
                    decoration: InputDecoration(
                      labelText: 'Private key',
                      alignLabelWithHint: true,
                      hintText: keep ? 'Saved — leave blank to keep it' : '-----BEGIN OPENSSH PRIVATE KEY-----\n…',
                      suffixIcon: IconButton(
                        tooltip: 'Paste',
                        onPressed: _pasteKey,
                        icon: const Icon(Icons.content_paste_rounded),
                      ),
                    ),
                    validator: (v) => ServerFormRules.privateKey(v, required: !keep),
                  ),
                  const SizedBox(height: Space.md),
                  TextFormField(
                    controller: _passphrase,
                    obscureText: true,
                    decoration: InputDecoration(
                      labelText: 'Passphrase (optional)',
                      helperText: keep ? 'Only used when you paste a new key' : null,
                    ),
                  ),
                ] else
                  TextFormField(
                    controller: _password,
                    obscureText: _obscure,
                    autocorrect: false,
                    enableSuggestions: false,
                    decoration: InputDecoration(
                      labelText: 'Password',
                      hintText: keep ? 'Saved — leave blank to keep it' : null,
                      suffixIcon: IconButton(
                        onPressed: () => setState(() => _obscure = !_obscure),
                        icon: Icon(_obscure ? Icons.visibility_rounded : Icons.visibility_off_rounded),
                      ),
                    ),
                    validator: (v) => ServerFormRules.password(v, required: !keep),
                  ),
                const SizedBox(height: Space.md),
                TextFormField(
                  controller: _tags,
                  autocorrect: false,
                  decoration: const InputDecoration(labelText: 'Tags', hintText: 'prod, eu-west, docker'),
                ),
                const SizedBox(height: Space.md),
                Row(
                  children: [
                    Icon(Icons.lock_outline_rounded, size: 14, color: p.textFaint),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        'Credentials stay in this device\'s secure storage. Host keys are pinned on first connect.',
                        style: TextStyle(fontSize: 12, color: p.textFaint),
                      ),
                    ),
                  ],
                ),
                if (_test != _TestState.idle) ...[const SizedBox(height: Space.md), _testPanel(p)],
                if (_editing) ...[
                  const SizedBox(height: Space.sm),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton.icon(
                      onPressed: widget.server!.hostKey == null
                          ? null
                          : () => resetHostKey(
                              context,
                              ref,
                              ref.read(serversProvider.notifier).byId(widget.server!.id) ?? widget.server!,
                            ),
                      icon: const Icon(Icons.key_off_rounded, size: 18),
                      label: const Text('Reset trusted host key'),
                    ),
                  ),
                ],
              ],
            ),
          ),
          Container(
            padding: const EdgeInsets.fromLTRB(Space.lg, Space.md, Space.lg, Space.md),
            decoration: BoxDecoration(
              border: Border(top: BorderSide(color: p.border)),
            ),
            child: Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: _test == _TestState.running || _saving ? null : _testConnection,
                    icon: _test == _TestState.running
                        ? const SizedBox.square(dimension: 14, child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.network_check_rounded, size: 18),
                    label: const Text('Test connection', overflow: TextOverflow.ellipsis),
                  ),
                ),
                const SizedBox(width: Space.sm),
                Expanded(
                  child: FilledButton(
                    onPressed: _saving ? null : _save,
                    child: _saving
                        ? const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2))
                        : Text(_editing ? 'Save' : 'Add server'),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _testPanel(SlashPalette p) {
    final (tone, icon, title) = switch (_test) {
      _TestState.ok => (Tone.success, Icons.check_circle_rounded, 'Connected'),
      _TestState.failed => (Tone.danger, Icons.error_rounded, 'Connection failed'),
      _ => (Tone.neutral, Icons.hourglass_top_rounded, 'Connecting…'),
    };
    final c = tone.color(p);
    return Panel(
      padding: const EdgeInsets.all(Space.md),
      borderColor: c.withValues(alpha: 0.4),
      color: c.withValues(alpha: 0.06),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 18, color: c),
          const SizedBox(width: Space.sm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(fontWeight: FontWeight.w600, color: c),
                ),
                if (_testMessage != null) ...[
                  const SizedBox(height: 2),
                  SelectableText(_testMessage!, style: TextStyle(fontSize: 12.5, color: p.textMuted, height: 1.4)),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}
