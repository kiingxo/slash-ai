import 'dart:async';

import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../ops_state.dart';
import 'slashd_client.dart';

/// What a server's slashd reported on connect.
class SlashdHello {
  const SlashdHello(this.raw);

  final Map<String, Object?> raw;

  String get version => '${raw['version'] ?? '?'}';
  String get arch => '${raw['arch'] ?? ''}';
  String get os => '${raw['os'] ?? ''}';
  String get hostname => '${raw['hostname'] ?? ''}';
  bool get isRoot => raw['is_root'] == true;
  Set<String> get capabilities => {for (final c in (raw['capabilities'] as List? ?? const [])) '$c'};
}

/// A live slashd session on one server.
class SlashdHandle {
  SlashdHandle(this.client, this.hello);

  final SlashdClient client;
  final SlashdHello hello;

  bool supports(String method) => hello.capabilities.isEmpty || hello.capabilities.contains(method);
}

/// Version bundled with this build of the app, or null when the binaries
/// aren't packaged (e.g. a web build).
final bundledSlashdVersionProvider = FutureProvider<String?>((ref) async {
  try {
    return (await rootBundle.loadString('assets/slashd/VERSION')).trim();
  } on Object {
    return null;
  }
});

/// Connects to slashd on [serverId]. Null when it isn't installed.
final slashdProvider = FutureProvider.family<SlashdHandle?, String>((ref, serverId) async {
  final conn = await ref.read(sshPoolProvider).connect(serverId);
  final check = await conn.runRaw(r'test -x "$HOME/.slash/bin/slashd" && "$HOME/.slash/bin/slashd" version', timeout: const Duration(seconds: 15));
  if (check.exitCode != 0) return null;
  final client = await SlashdClient.start(conn);
  ref.onDispose(client.close);
  // When slashd goes away (removed, restarted, connection dropped), probe
  // again so the panel shows the truth instead of a frozen stream.
  unawaited(
    client.closed.then((_) async {
      await Future<void>.delayed(const Duration(seconds: 2));
      if (ref.mounted) ref.invalidateSelf();
    }),
  );
  final hello = SlashdHello(await client.callMap('hello', const {}, const Duration(seconds: 15)));
  return SlashdHandle(client, hello);
});

/// Installs or updates slashd from the binaries bundled in the app, then
/// registers its background service. Returns the installed version.
Future<String> installSlashd(SshPool pool, String serverId) async {
  final conn = await pool.connect(serverId);
  final uname = (await conn.runRaw('uname -m', timeout: const Duration(seconds: 15))).stdoutText.trim();
  final arch = switch (uname) {
    'x86_64' || 'amd64' => 'x86_64',
    'aarch64' || 'arm64' => 'aarch64',
    _ => throw StateError('slashd has no build for $uname yet (x86_64 and aarch64 only).'),
  };
  final gz = await rootBundle.load('assets/slashd/slashd-$arch.gz');
  final up = await conn.runRaw(
    r'set -e; mkdir -p "$HOME/.slash/bin"; gunzip -c > "$HOME/.slash/bin/slashd.new"; '
    r'chmod 755 "$HOME/.slash/bin/slashd.new"; "$HOME/.slash/bin/slashd.new" version >/dev/null; '
    r'mv -f "$HOME/.slash/bin/slashd.new" "$HOME/.slash/bin/slashd"; "$HOME/.slash/bin/slashd" version',
    stdin: gz.buffer.asUint8List(gz.offsetInBytes, gz.lengthInBytes),
    timeout: const Duration(minutes: 3),
  );
  if (up.exitCode != 0) throw StateError('Install failed: ${up.stderrText.trim()}');
  final service = await conn.runRaw(r'"$HOME/.slash/bin/slashd" install-service 2>&1', timeout: const Duration(minutes: 1));
  final version = up.stdoutText.trim();
  if (service.exitCode != 0) {
    throw StateError('Installed $version, but the background service did not start: ${service.stdoutText.trim()}');
  }
  return version;
}
