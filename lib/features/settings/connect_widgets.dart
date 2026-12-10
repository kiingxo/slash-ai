import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../ai/ai_settings.dart';
import '../../ai/llm.dart';
import '../../ai/providers/catalog.dart';
import '../../core/config/env.dart';
import '../../core/util/fuzzy.dart';
import '../../design/design.dart';
import '../../github/device_flow.dart';
import '../../github/github_state.dart';

/// Pick a provider, paste a key, choose a model, test the connection.
class ProviderEditor extends ConsumerStatefulWidget {
  const ProviderEditor({super.key, this.onSaved, this.compact = false});

  final VoidCallback? onSaved;

  /// Hide the effort selector (onboarding).
  final bool compact;

  @override
  ConsumerState<ProviderEditor> createState() => _ProviderEditorState();
}

class _ProviderEditorState extends ConsumerState<ProviderEditor> {
  final _key = TextEditingController();
  final _model = TextEditingController();
  final _baseUrl = TextEditingController();
  String? _selected;
  bool _obscure = true;
  bool _busy = false;
  List<String>? _models;
  String? _status;
  Tone _statusTone = Tone.neutral;

  @override
  void dispose() {
    _key.dispose();
    _model.dispose();
    _baseUrl.dispose();
    super.dispose();
  }

  void _load(AiSettings s, String id) {
    final c = s.configs[id]!;
    _selected = id;
    _key.text = c.apiKey ?? '';
    _model.text = c.model;
    _baseUrl.text = c.baseUrl ?? '';
    _models = null;
    _status = null;
  }

  ProviderConfig _draft(ProviderInfo info) => ProviderConfig(
    info: info,
    model: _model.text.trim(),
    apiKey: _key.text.trim().isEmpty ? null : _key.text.trim(),
    baseUrl: _baseUrl.text.trim().isEmpty ? null : _baseUrl.text.trim(),
  );

  Future<void> _fetchModels(ProviderInfo info) async {
    setState(() => _busy = true);
    try {
      final models = await _draft(info).listModels();
      setState(() {
        _models = models;
        _status = models.isEmpty ? 'No models listed — type one in.' : '${models.length} models available.';
        _statusTone = Tone.neutral;
      });
    } on Object catch (e) {
      setState(() {
        _status = '$e';
        _statusTone = Tone.danger;
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _test(ProviderInfo info) async {
    setState(() {
      _busy = true;
      _status = 'Testing…';
      _statusTone = Tone.neutral;
    });
    try {
      final reply = await _draft(info).build().ask('Reply with exactly: ok', maxTokens: 2000);
      setState(() {
        _status = 'Connected — model replied “${reply.trim().split('\n').first}”.';
        _statusTone = Tone.success;
      });
    } on Object catch (e) {
      setState(() {
        _status = '$e';
        _statusTone = Tone.danger;
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _save(ProviderInfo info) async {
    await ref.read(aiSettingsProvider.notifier).save(
      info.id,
      apiKey: info.needsKey ? _key.text : null,
      model: _model.text,
      baseUrl: _baseUrl.text,
    );
    if (!mounted) return;
    showToast(context, '${info.name} saved and active.', tone: Tone.success);
    widget.onSaved?.call();
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(aiSettingsProvider).value;
    if (settings == null) return const LoadingState();
    if (_selected == null) _load(settings, settings.activeId);
    final info = Providers.byId(_selected!);
    final p = context.palette;
    final ready = _draft(info).isReady;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        DropdownButtonFormField<String>(
          initialValue: _selected,
          isExpanded: true,
          decoration: const InputDecoration(labelText: 'Provider', prefixIcon: Icon(Icons.auto_awesome_rounded, size: 18)),
          items: [
            for (final prov in Providers.all)
              DropdownMenuItem(
                value: prov.id,
                child: Row(
                  children: [
                    Expanded(child: Text(prov.name)),
                    if (settings.configs[prov.id]!.isReady && (prov.needsKey || prov.id == settings.activeId))
                      Icon(Icons.check_circle_rounded, size: 16, color: p.success),
                  ],
                ),
              ),
          ],
          onChanged: (id) {
            if (id != null) setState(() => _load(settings, id));
          },
        ),
        const SizedBox(height: Space.md),
        if (info.needsKey)
          TextField(
            controller: _key,
            obscureText: _obscure,
            autocorrect: false,
            enableSuggestions: false,
            onChanged: (_) => setState(() {}),
            decoration: InputDecoration(
              labelText: 'API key',
              prefixIcon: const Icon(Icons.key_rounded, size: 18),
              suffixIcon: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IconButton(
                    tooltip: _obscure ? 'Show' : 'Hide',
                    icon: Icon(_obscure ? Icons.visibility_outlined : Icons.visibility_off_outlined, size: 18),
                    onPressed: () => setState(() => _obscure = !_obscure),
                  ),
                  if (info.keyUrl != null)
                    IconButton(
                      tooltip: 'Get a key',
                      icon: const Icon(Icons.open_in_new_rounded, size: 18),
                      onPressed: () => launchUrl(Uri.parse(info.keyUrl!)),
                    ),
                ],
              ),
              helperText: 'Stored in the system keychain on this device.',
            ),
          ),
        if (info.editableBaseUrl) ...[
          const SizedBox(height: Space.sm),
          TextField(
            controller: _baseUrl,
            onChanged: (_) => setState(() {}),
            decoration: InputDecoration(
              labelText: 'Base URL',
              hintText: info.baseUrl.isEmpty ? 'https://host/v1' : info.baseUrl,
              prefixIcon: const Icon(Icons.link_rounded, size: 18),
            ),
          ),
        ],
        const SizedBox(height: Space.md),
        Autocomplete<String>(
          key: ValueKey('model-$_selected-${_models?.length}'),
          initialValue: TextEditingValue(text: _model.text),
          optionsBuilder: (v) {
            final options = {...?_models, ...info.suggestedModels}.toList();
            if (v.text.isEmpty || options.contains(v.text)) return options;
            return fuzzyRank(v.text, options, (s) => s).take(30);
          },
          onSelected: (m) => setState(() => _model.text = m),
          fieldViewBuilder: (context, controller, focus, onSubmit) => TextField(
            controller: controller,
            focusNode: focus,
            onChanged: (v) => setState(() => _model.text = v),
            style: SlashTheme.mono(size: 14),
            decoration: InputDecoration(
              labelText: 'Model',
              prefixIcon: const Icon(Icons.memory_rounded, size: 18),
              suffixIcon: IconButton(
                tooltip: 'Fetch available models',
                icon: const Icon(Icons.refresh_rounded, size: 18),
                onPressed: _busy ? null : () => _fetchModels(info),
              ),
            ),
          ),
        ),
        if (!widget.compact) ...[
          const SizedBox(height: Space.md),
          Text('Effort', style: TextStyle(color: p.textMuted, fontSize: 12.5)),
          const SizedBox(height: Space.xs),
          SegmentedButton<Effort>(
            showSelectedIcon: false,
            style: const ButtonStyle(visualDensity: VisualDensity.compact, padding: WidgetStatePropertyAll(EdgeInsets.zero)),
            segments: [
              for (final e in Effort.values)
                ButtonSegment(value: e, label: Text(e.name, style: SlashTheme.mono(size: 12))),
            ],
            selected: {settings.effort},
            onSelectionChanged: (s) => ref.read(aiSettingsProvider.notifier).setEffort(s.first),
          ),
        ],
        if (_status != null) ...[
          const SizedBox(height: Space.md),
          Text(_status!, style: TextStyle(color: _statusTone == Tone.neutral ? p.textMuted : _statusTone.color(p))),
        ],
        const SizedBox(height: Space.md),
        Row(
          children: [
            OutlinedButton(onPressed: !_busy && ready ? () => _test(info) : null, child: const Text('Test')),
            const SizedBox(width: Space.sm),
            FilledButton(onPressed: !_busy && ready ? () => _save(info) : null, child: const Text('Save & use')),
            const Spacer(),
            if (settings.configs[info.id]!.apiKey != null)
              TextButton(
                onPressed: () async {
                  await ref.read(aiSettingsProvider.notifier).forget(info.id);
                  setState(() => _key.clear());
                },
                child: Text('Forget key', style: TextStyle(color: p.danger)),
              ),
          ],
        ),
      ],
    );
  }
}

/// GitHub sign-in: device flow when a client id is configured, plus a token
/// fallback that always works.
class GitHubConnect extends ConsumerStatefulWidget {
  const GitHubConnect({super.key, this.onConnected});

  final VoidCallback? onConnected;

  @override
  ConsumerState<GitHubConnect> createState() => _GitHubConnectState();
}

class _GitHubConnectState extends ConsumerState<GitHubConnect> {
  final _token = TextEditingController();
  bool _useToken = !Env.hasGithubClientId;
  bool _busy = false;
  DeviceCode? _code;
  bool _cancelled = false;
  String? _error;

  @override
  void dispose() {
    _cancelled = true;
    _token.dispose();
    super.dispose();
  }

  Future<void> _deviceFlow() async {
    setState(() {
      _busy = true;
      _error = null;
      _cancelled = false;
    });
    try {
      final flow = GitHubDeviceFlow(Env.githubClientId);
      final code = await flow.start();
      if (!mounted) return;
      setState(() => _code = code);
      await Clipboard.setData(ClipboardData(text: code.userCode));
      unawaited(launchUrl(code.verificationUri));
      final token = await flow.poll(code, cancelled: () => _cancelled);
      await _signIn(token);
    } on Object catch (e) {
      if (mounted && !_cancelled) setState(() => _error = '$e');
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _code = null;
        });
      }
    }
  }

  Future<void> _signIn(String token) async {
    final user = await ref.read(githubSessionProvider.notifier).signIn(token);
    if (!mounted) return;
    showToast(context, 'Signed in as ${user.login}', tone: Tone.success);
    widget.onConnected?.call();
  }

  Future<void> _withToken() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await _signIn(_token.text);
    } on Object catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final session = ref.watch(githubSessionProvider).value;

    if (session != null) {
      return Row(
        children: [
          Avatar(url: session.user.avatarUrl, name: session.user.login, size: 36),
          const SizedBox(width: Space.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(session.user.display, style: const TextStyle(fontWeight: FontWeight.w600)),
                Text('@${session.user.login}', style: TextStyle(color: p.textMuted)),
              ],
            ),
          ),
          TextButton(
            onPressed: () async {
              final ok = await confirm(context, title: 'Sign out of GitHub?', message: 'The token is removed from this device.', confirmLabel: 'Sign out');
              if (ok) {
                await ref.read(githubSessionProvider.notifier).signOut();
                ref.read(workspaceProvider.notifier).clear();
              }
            },
            child: Text('Sign out', style: TextStyle(color: p.danger)),
          ),
        ],
      );
    }

    if (_code != null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Code copied. Paste it on the GitHub page that just opened and tap Authorize. Slash connects on its own.', style: TextStyle(color: p.textMuted, height: 1.4)),
          const SizedBox(height: Space.sm),
          Row(
            children: [
              SelectableText(
                _code!.userCode,
                style: SlashTheme.mono(size: 28, weight: FontWeight.w600, color: p.accent).copyWith(letterSpacing: 4),
              ),
              const SizedBox(width: Space.sm),
              IconButton(
                tooltip: 'Copy',
                icon: const Icon(Icons.copy_rounded, size: 18),
                onPressed: () => copyToClipboard(context, _code!.userCode, label: 'Code copied'),
              ),
            ],
          ),
          const SizedBox(height: Space.sm),
          Row(
            children: [
              const SizedBox.square(dimension: 14, child: CircularProgressIndicator(strokeWidth: 2)),
              const SizedBox(width: Space.sm),
              Expanded(child: Text('Waiting for approval at ${_code!.verificationUri.host}…', style: TextStyle(color: p.textMuted))),
              TextButton(onPressed: () => launchUrl(_code!.verificationUri), child: const Text('Open')),
              TextButton(onPressed: () => setState(() => _cancelled = true), child: const Text('Cancel')),
            ],
          ),
        ],
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!_useToken)
          FilledButton.icon(
            onPressed: _busy ? null : _deviceFlow,
            icon: const Icon(Icons.login_rounded),
            label: const Text('Sign in with GitHub'),
          )
        else ...[
          TextField(
            controller: _token,
            obscureText: true,
            autocorrect: false,
            onChanged: (_) => setState(() {}),
            onSubmitted: (_) => _withToken(),
            decoration: InputDecoration(
              labelText: 'Personal access token',
              prefixIcon: const Icon(Icons.key_rounded, size: 18),
              helperText: 'Scopes: repo, workflow, read:user, notifications',
              suffixIcon: IconButton(
                tooltip: 'Create a token',
                icon: const Icon(Icons.open_in_new_rounded, size: 18),
                onPressed: () => launchUrl(Uri.parse(
                  'https://github.com/settings/tokens/new?description=Slash&scopes=repo,workflow,read:user,notifications',
                )),
              ),
            ),
          ),
          const SizedBox(height: Space.sm),
          FilledButton(
            onPressed: _busy || _token.text.trim().isEmpty ? null : _withToken,
            child: _busy ? const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2)) : const Text('Connect'),
          ),
        ],
        if (Env.hasGithubClientId)
          TextButton(
            onPressed: () => setState(() => _useToken = !_useToken),
            child: Text(_useToken ? 'Use browser sign-in instead' : 'Use a personal access token'),
          ),
        if (_error != null) ...[
          const SizedBox(height: Space.sm),
          Text(_error!, style: TextStyle(color: p.danger)),
        ],
      ],
    );
  }
}
