import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/storage/prefs.dart';
import '../core/storage/vault.dart';
import 'llm.dart';
import 'providers/catalog.dart';

/// User's AI configuration: which provider is active and each one's settings.
class AiSettings {
  const AiSettings({
    required this.activeId,
    required this.configs,
    required this.effort,
  });

  final String activeId;
  final Map<String, ProviderConfig> configs;
  final Effort effort;

  ProviderConfig get active => configs[activeId]!;
  bool get isReady => active.isReady;

  /// Providers with credentials saved, in catalog order.
  List<ProviderConfig> get ready =>
      [for (final p in Providers.all) if (configs[p.id]!.isReady) configs[p.id]!];

  AiSettings copyWith({
    String? activeId,
    Map<String, ProviderConfig>? configs,
    Effort? effort,
  }) => AiSettings(
    activeId: activeId ?? this.activeId,
    configs: configs ?? this.configs,
    effort: effort ?? this.effort,
  );
}

class AiSettingsController extends AsyncNotifier<AiSettings> {
  Prefs get _prefs => ref.read(prefsProvider);
  Vault get _vault => ref.read(vaultProvider);

  @override
  Future<AiSettings> build() async {
    final configs = <String, ProviderConfig>{};
    for (final info in Providers.all) {
      configs[info.id] = ProviderConfig(
        info: info,
        model: _prefs.string(PrefKeys.providerModel(info.id)) ?? info.defaultModel,
        baseUrl: _prefs.string(PrefKeys.providerBaseUrl(info.id)),
        apiKey: await _vault.read(VaultKeys.providerKey(info.id)),
      );
    }
    var activeId = _prefs.string(PrefKeys.activeProvider);
    // Keyless providers (Ollama) only count once the user picks them.
    if (activeId == null || !configs.containsKey(activeId)) {
      activeId = configs.values
              .where((c) => c.isReady && c.info.needsKey)
              .map((c) => c.info.id)
              .firstOrNull ??
          Providers.anthropic.id;
    }
    final effort = Effort.values.asNameMap()[_prefs.string(PrefKeys.effort)] ??
        Effort.medium;
    return AiSettings(activeId: activeId, configs: configs, effort: effort);
  }

  Future<void> save(
    String providerId, {
    String? apiKey,
    String? model,
    String? baseUrl,
    bool activate = true,
  }) async {
    final current = await future;
    final old = current.configs[providerId]!;
    if (apiKey != null) {
      await _vault.write(VaultKeys.providerKey(providerId), apiKey);
    }
    if (model != null) {
      await _prefs.setString(PrefKeys.providerModel(providerId), model.trim());
    }
    if (baseUrl != null) {
      await _prefs.setString(
        PrefKeys.providerBaseUrl(providerId),
        baseUrl.trim().isEmpty ? null : baseUrl.trim(),
      );
    }
    final updated = ProviderConfig(
      info: old.info,
      model: model?.trim() ?? old.model,
      apiKey: apiKey == null ? old.apiKey : (apiKey.trim().isEmpty ? null : apiKey.trim()),
      baseUrl: baseUrl ?? old.baseUrl,
    );
    if (activate) await _prefs.setString(PrefKeys.activeProvider, providerId);
    state = AsyncData(
      current.copyWith(
        configs: {...current.configs, providerId: updated},
        activeId: activate ? providerId : null,
      ),
    );
  }

  Future<void> activate(String providerId) async {
    final current = await future;
    await _prefs.setString(PrefKeys.activeProvider, providerId);
    state = AsyncData(current.copyWith(activeId: providerId));
  }

  Future<void> setModel(String model) async {
    final current = await future;
    await save(current.activeId, model: model);
  }

  Future<void> setEffort(Effort effort) async {
    final current = await future;
    await _prefs.setString(PrefKeys.effort, effort.name);
    state = AsyncData(current.copyWith(effort: effort));
  }

  Future<void> forget(String providerId) async {
    await save(providerId, apiKey: '', activate: false);
  }
}

final aiSettingsProvider =
    AsyncNotifierProvider<AiSettingsController, AiSettings>(AiSettingsController.new);

/// The active model client, or null until a provider is configured.
final llmProvider = Provider<LlmClient?>((ref) {
  final settings = ref.watch(aiSettingsProvider).value;
  if (settings == null || !settings.isReady) return null;
  return settings.active.build();
});
