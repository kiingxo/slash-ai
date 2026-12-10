import 'package:http/http.dart' as http;

import '../llm.dart';
import 'anthropic.dart';
import 'openai_compat.dart';

enum ProviderKind { anthropic, openAiCompatible }

/// A model vendor Slash can talk to.
class ProviderInfo {
  const ProviderInfo({
    required this.id,
    required this.name,
    required this.kind,
    required this.defaultModel,
    required this.suggestedModels,
    this.baseUrl = '',
    this.needsKey = true,
    this.keyUrl,
    this.blurb = '',
    this.editableBaseUrl = false,
  });

  final String id;
  final String name;
  final ProviderKind kind;
  final String defaultModel;
  final List<String> suggestedModels;
  final String baseUrl;
  final bool needsKey;
  final String? keyUrl;
  final String blurb;
  final bool editableBaseUrl;
}

abstract final class Providers {
  static const anthropic = ProviderInfo(
    id: 'anthropic',
    name: 'Anthropic',
    kind: ProviderKind.anthropic,
    defaultModel: 'claude-opus-5-5',
    suggestedModels: [
      'claude-opus-5-5',
      'claude-sonnet-5-5',
      'claude-haiku-5-5',
      'claude-fable-5-2',
    ],
    keyUrl: 'https://console.anthropic.com/settings/keys',
    blurb: 'Claude — best-in-class for agentic coding and long tool loops.',
  );

  static const openai = ProviderInfo(
    id: 'openai',
    name: 'OpenAI',
    kind: ProviderKind.openAiCompatible,
    baseUrl: 'https://api.openai.com/v1',
    defaultModel: 'gpt-5',
    suggestedModels: ['gpt-5', 'gpt-5-mini'],
    keyUrl: 'https://platform.openai.com/api-keys',
    blurb: 'GPT models through the Chat Completions API.',
  );

  static const openrouter = ProviderInfo(
    id: 'openrouter',
    name: 'OpenRouter',
    kind: ProviderKind.openAiCompatible,
    baseUrl: 'https://openrouter.ai/api/v1',
    defaultModel: 'anthropic/claude-sonnet-4.5',
    suggestedModels: [],
    keyUrl: 'https://openrouter.ai/keys',
    blurb: 'One key, hundreds of models. Browse the live model list.',
  );

  static const gemini = ProviderInfo(
    id: 'gemini',
    name: 'Google Gemini',
    kind: ProviderKind.openAiCompatible,
    baseUrl: 'https://generativelanguage.googleapis.com/v1beta/openai',
    defaultModel: 'gemini-2.5-flash',
    suggestedModels: ['gemini-2.5-pro', 'gemini-2.5-flash'],
    keyUrl: 'https://aistudio.google.com/apikey',
    blurb: 'Gemini via Google’s OpenAI-compatible endpoint.',
  );

  static const ollama = ProviderInfo(
    id: 'ollama',
    name: 'Ollama (local)',
    kind: ProviderKind.openAiCompatible,
    baseUrl: 'http://localhost:11434/v1',
    defaultModel: 'llama3.2',
    suggestedModels: [],
    needsKey: false,
    editableBaseUrl: true,
    blurb: 'Run open models on your own machine or LAN box.',
  );

  static const custom = ProviderInfo(
    id: 'custom',
    name: 'Custom endpoint',
    kind: ProviderKind.openAiCompatible,
    baseUrl: '',
    defaultModel: '',
    suggestedModels: [],
    needsKey: false,
    editableBaseUrl: true,
    blurb: 'Any OpenAI-compatible server: Groq, Together, LM Studio, vLLM…',
  );

  static const all = [anthropic, openai, openrouter, gemini, ollama, custom];

  static ProviderInfo byId(String id) =>
      all.firstWhere((p) => p.id == id, orElse: () => anthropic);
}

/// Everything needed to build a client for one provider.
class ProviderConfig {
  const ProviderConfig({
    required this.info,
    required this.model,
    this.apiKey,
    this.baseUrl,
  });

  final ProviderInfo info;
  final String model;
  final String? apiKey;
  final String? baseUrl;

  String get effectiveBaseUrl =>
      (baseUrl == null || baseUrl!.trim().isEmpty) ? info.baseUrl : baseUrl!.trim();

  bool get isReady =>
      model.trim().isNotEmpty &&
      (!info.needsKey || (apiKey?.isNotEmpty ?? false)) &&
      (info.kind == ProviderKind.anthropic || effectiveBaseUrl.isNotEmpty);

  LlmClient build({http.Client? httpClient}) => switch (info.kind) {
    ProviderKind.anthropic => AnthropicClient(
      apiKey: apiKey ?? '',
      model: model,
      baseUrl: baseUrl,
      httpClient: httpClient,
    ),
    ProviderKind.openAiCompatible => OpenAiCompatClient(
      providerId: info.id,
      baseUrl: effectiveBaseUrl,
      model: model,
      apiKey: apiKey,
      httpClient: httpClient,
      extraHeaders: info.id == 'openrouter'
          ? const {'HTTP-Referer': 'https://github.com/kiingxo/slash-ai', 'X-Title': 'Slash'}
          : const {},
    ),
  };

  Future<List<String>> listModels() async {
    final client = build();
    final models = switch (client) {
      AnthropicClient() => await client.listModels(),
      OpenAiCompatClient() => await client.listModels(),
      _ => const <String>[],
    };
    return models;
  }
}
