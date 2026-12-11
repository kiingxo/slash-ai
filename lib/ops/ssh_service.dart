import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';

import 'models.dart';
import 'parsers.dart';

class SshException implements Exception {
  const SshException(this.message);
  final String message;

  @override
  String toString() => message;
}

/// Credentials resolved from the vault at connect time.
class SshSecret {
  const SshSecret({this.password, this.privateKey, this.passphrase});

  final String? password;
  final String? privateKey;
  final String? passphrase;
}

/// Called when a server presents a host key we have not pinned yet.
/// Return true to trust (and pin) it.
/// dartssh2 hands over the fingerprint as the bytes of an OpenSSH-style
/// `SHA256:<base64>` string. Show that text, the form `ssh-keygen -l` and
/// cloud consoles print; fall back to hex for anything else.
String hostKeyFingerprint(List<int> bytes) {
  final text = String.fromCharCodes(bytes);
  if (RegExp(r'^(SHA256|MD5):[A-Za-z0-9+/=:]+$').hasMatch(text)) return text;
  return _hex(bytes);
}

String _hex(List<int> bytes) => bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join(':');

/// Pins saved before the readable form were stored as hex of the same bytes.
bool pinMatches(String pinned, List<int> bytes) => pinned == hostKeyFingerprint(bytes) || pinned == _hex(bytes);

typedef TrustHostKey = Future<bool> Function(ServerProfile server, String fingerprint);

/// One live, authenticated SSH connection.
class SshConnection {
  SshConnection._(this.server, this._client);

  final ServerProfile server;
  final SSHClient _client;

  bool get isClosed => _client.isClosed;

  static Future<SshConnection> open(
    ServerProfile server,
    SshSecret secret, {
    required TrustHostKey trust,
    void Function(String fingerprint)? onPinned,
  }) async {
    if (kIsWeb) {
      throw const SshException('SSH needs a native build — browsers cannot open raw sockets.');
    }
    List<SSHKeyPair>? identities;
    if (server.auth == SshAuth.key) {
      final pem = secret.privateKey;
      if (pem == null || pem.isEmpty) throw const SshException('No private key saved for this server.');
      try {
        identities = SSHKeyPair.fromPem(pem, secret.passphrase?.isEmpty ?? true ? null : secret.passphrase);
      } catch (e) {
        throw SshException('Could not read the private key: $e');
      }
    }

    final SSHSocket socket;
    try {
      socket = await SSHSocket.connect(server.host, server.port, timeout: const Duration(seconds: 10));
    } catch (e) {
      throw SshException('Could not reach ${server.host}:${server.port} — $e');
    }

    String? mismatch;
    final client = SSHClient(
      socket,
      username: server.username,
      identities: identities,
      onPasswordRequest: server.auth == SshAuth.password ? () => secret.password : null,
      keepAliveInterval: const Duration(seconds: 20),
      onVerifyHostKey: (type, fingerprint) async {
        final fp = hostKeyFingerprint(fingerprint);
        final pinned = server.hostKey;
        if (pinned != null) {
          if (pinMatches(pinned, fingerprint)) return true;
          mismatch = fp;
          return false;
        }
        final ok = await trust(server, '$type $fp');
        if (ok) onPinned?.call(fp);
        return ok;
      },
    );

    try {
      await client.authenticated;
    } catch (e) {
      unawaited(client.close());
      if (mismatch != null) {
        throw SshException(
          'Host key for ${server.host} changed (now $mismatch). This can mean the '
          'server was rebuilt — or that someone is intercepting the connection. '
          'Reset the trusted key in the server settings only if you expected this.',
        );
      }
      throw SshException('Authentication failed for ${server.endpoint}: $e');
    }
    return SshConnection._(server, client);
  }

  Future<CommandResult> run(String command, {Duration timeout = const Duration(minutes: 2)}) async {
    final watch = Stopwatch()..start();
    final SSHRunResult result;
    try {
      result = await _client.runWithResult(command).timeout(timeout);
    } on TimeoutException {
      throw SshException('Timed out after ${timeout.inSeconds}s: $command');
    }
    return CommandResult(
      command: command,
      stdout: utf8.decode(result.stdout, allowMalformed: true),
      stderr: utf8.decode(result.stderr, allowMalformed: true),
      exitCode: result.exitCode,
      at: DateTime.now(),
      elapsed: watch.elapsed,
    );
  }

  /// Opens a TCP channel to [host]:[port] as seen from the server.
  Future<SSHSocket> forward(String host, int port) => _client.forwardLocal(host, port);

  /// Opens a long-lived exec channel (e.g. an RPC daemon on stdio).
  Future<ExecChannel> channel(String command) async => ExecChannel._(await _client.execute(command));

  /// Runs [command], optionally feeding [stdin], and returns raw bytes.
  /// Used for file transfer, where output must not be decoded.
  Future<RawCommandResult> runRaw(
    String command, {
    List<int>? stdin,
    Duration timeout = const Duration(minutes: 2),
  }) async {
    final watch = Stopwatch()..start();
    final session = await _client.execute(command);
    final out = BytesBuilder(copy: false);
    final err = BytesBuilder(copy: false);
    final outDone = session.stdout.listen(out.add).asFuture<void>();
    final errDone = session.stderr.listen(err.add).asFuture<void>();
    if (stdin != null && stdin.isNotEmpty) session.write(Uint8List.fromList(stdin));
    await session.stdin.close();
    try {
      await Future.wait([outDone, errDone, session.done]).timeout(timeout);
    } on TimeoutException {
      session.close();
      throw SshException('Timed out after ${timeout.inSeconds}s');
    }
    return RawCommandResult(
      exitCode: session.exitCode,
      stdout: out.takeBytes(),
      stderr: err.takeBytes(),
      elapsed: watch.elapsed,
    );
  }

  /// A full probe, or with [light] only the numbers (see [lightProbeScript]).
  Future<ServerSnapshot> snapshot({bool light = false}) async {
    final r = await run('sh -c ${shellQuote(light ? lightProbeScript : probeScript)}', timeout: const Duration(seconds: 30));
    return parseSnapshot(r.stdout);
  }

  /// Streams output of a long-running command (e.g. `docker logs -f`).
  /// Cancel the subscription to stop it.
  Stream<String> follow(String command) {
    late StreamController<String> controller;
    SSHSession? session;
    controller = StreamController<String>(
      onListen: () async {
        try {
          session = await _client.execute(command);
          final out = session!.stdout.cast<List<int>>().transform(const Utf8Decoder(allowMalformed: true));
          final err = session!.stderr.cast<List<int>>().transform(const Utf8Decoder(allowMalformed: true));
          var open = 2;
          void done() {
            if (--open == 0) controller.close();
          }
          out.listen(controller.add, onError: controller.addError, onDone: done);
          err.listen(controller.add, onError: controller.addError, onDone: done);
        } catch (e) {
          controller.addError(e);
          await controller.close();
        }
      },
      onCancel: () => session?.close(),
    );
    return controller.stream;
  }

  /// Interactive PTY shell for the terminal.
  Future<ShellSession> shell({int width = 80, int height = 24}) async {
    final session = await _client.shell(pty: SSHPtyConfig(width: width, height: height));
    return ShellSession._(session);
  }

  void close() => _client.close();
}

class ShellSession {
  ShellSession._(this._session);

  final SSHSession _session;

  Stream<Uint8List> get stdout => _session.stdout;
  Stream<Uint8List> get stderr => _session.stderr;
  Future<void> get done => _session.done;

  void write(String data) => _session.write(utf8.encode(data));

  void resize(int width, int height, int pixelWidth, int pixelHeight) =>
      _session.resizeTerminal(width, height, pixelWidth, pixelHeight);

  void close() => _session.close();
}

/// A running remote process with open stdin/stdout.
class ExecChannel {
  ExecChannel._(this._session);

  final SSHSession _session;

  Stream<Uint8List> get stdout => _session.stdout;
  Stream<Uint8List> get stderr => _session.stderr;
  Future<void> get done => _session.done;
  int? get exitCode => _session.exitCode;

  void write(List<int> data) => _session.write(Uint8List.fromList(data));

  /// Closes the process's stdin (EOF) while keeping its output open.
  Future<void> writeEof() async {
    try {
      await _session.stdin.close();
    } on Object {
      // Already closed.
    }
  }

  void close() => _session.close();
}

class RawCommandResult {
  const RawCommandResult({required this.exitCode, required this.stdout, required this.stderr, required this.elapsed});

  final int? exitCode;
  final Uint8List stdout;
  final Uint8List stderr;
  final Duration elapsed;

  String get stdoutText => utf8.decode(stdout, allowMalformed: true);
  String get stderrText => utf8.decode(stderr, allowMalformed: true);
}

/// Common actions, with names validated before they reach a shell.
abstract final class OpsCommands {
  static String _checked(String name) {
    if (!safeName.hasMatch(name)) throw SshException('Unsafe name: $name');
    return name;
  }

  static String container(String action, String name) =>
      'docker $action ${_checked(name)}';

  static String containerLogs(String name, {int tail = 200, bool follow = false}) =>
      'docker logs --timestamps --tail $tail${follow ? ' -f' : ''} ${_checked(name)} 2>&1';

  static String service(String action, String name) =>
      'sudo -n systemctl $action ${_checked(name)}';

  static String serviceLogs(String name, {int lines = 200, bool follow = false}) =>
      'journalctl -u ${_checked(name)} -n $lines --no-pager -o short-iso${follow ? ' -f' : ''}';
}
