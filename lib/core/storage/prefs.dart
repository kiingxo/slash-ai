import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Typed wrapper over [SharedPreferences] for non-secret state.
class Prefs {
  Prefs(this._prefs);

  final SharedPreferences _prefs;

  static Future<Prefs> open() async =>
      Prefs(await SharedPreferences.getInstance());

  String? string(String key) => _prefs.getString(key);
  bool? flag(String key) => _prefs.getBool(key);
  int? integer(String key) => _prefs.getInt(key);

  Future<void> setString(String key, String? value) => value == null
      ? _prefs.remove(key)
      : _prefs.setString(key, value);

  Future<void> setFlag(String key, bool value) => _prefs.setBool(key, value);

  Future<void> setInt(String key, int value) => _prefs.setInt(key, value);

  /// Reads JSON written by [setJson]; returns null on missing or corrupt data.
  Object? json(String key) {
    final raw = _prefs.getString(key);
    if (raw == null) return null;
    try {
      return jsonDecode(raw);
    } on FormatException {
      return null;
    }
  }

  Future<void> setJson(String key, Object? value) =>
      _prefs.setString(key, jsonEncode(value));

  Future<void> remove(String key) => _prefs.remove(key);

  Future<void> clear() => _prefs.clear();
}

abstract final class PrefKeys {
  static const onboarded = 'app.onboarded';
  static const themeMode = 'app.themeMode';
  static const activeProvider = 'ai.activeProvider';
  static String providerModel(String id) => 'ai.$id.model';
  static String providerBaseUrl(String id) => 'ai.$id.baseUrl';
  static const effort = 'ai.effort';
  static const githubUser = 'github.user';
  static const activeRepo = 'github.activeRepo';
  static const recentRepos = 'github.recentRepos';
  static const servers = 'ops.servers';
  static const runbooks = 'ops.runbooks';
  static String lastSnapshot(String serverId) => 'ops.$serverId.snapshot';
  static const sessions = 'agent.sessions';
  static const commandHistory = 'commands.history';
  static const pinnedCommands = 'commands.pinned';
}

/// Overridden in `main()` once [SharedPreferences] has loaded.
final prefsProvider = Provider<Prefs>(
  (ref) => throw StateError('prefsProvider must be overridden at startup'),
);
