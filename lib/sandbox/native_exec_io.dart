import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../env/environment.dart';

/// iOS forbids spawning processes; Android, macOS, Linux and Windows allow it.
bool get nativeExecSupported => !Platform.isIOS;

String get nativeShellName => Platform.isAndroid
    ? 'Android toybox sh'
    : Platform.isWindows
    ? 'cmd'
    : 'sh';

Future<String?> appStorageDir() async => (await getApplicationSupportDirectory()).path;

/// Runs [command] with the platform shell inside [workingDirectory], with a
/// scrubbed environment (HOME and TMPDIR point into the workspace).
Future<ExecResult> nativeExec(
  String command, {
  required String workingDirectory,
  required Duration timeout,
  Map<String, String>? env,
}) async {
  if (!nativeExecSupported) throw const EnvException('iOS does not allow apps to run native processes.');
  final shell = Platform.isAndroid
      ? '/system/bin/sh'
      : Platform.isWindows
      ? 'cmd.exe'
      : '/bin/sh';
  final args = Platform.isWindows ? ['/c', command] : ['-c', command];
  final tmp = Directory('$workingDirectory/.slash/tmp')..createSync(recursive: true);
  final watch = Stopwatch()..start();
  final process = await Process.start(
    shell,
    args,
    workingDirectory: workingDirectory,
    environment: {
      'HOME': workingDirectory,
      'TMPDIR': tmp.path,
      'PATH': Platform.environment['PATH'] ?? '/system/bin:/usr/bin:/bin',
      'LANG': 'C.UTF-8',
      'TERM': 'dumb',
      ...?env,
    },
    includeParentEnvironment: false,
  );
  final out = StringBuffer();
  final err = StringBuffer();
  final a = process.stdout.transform(const Utf8Decoder(allowMalformed: true)).listen(out.write).asFuture<void>();
  final b = process.stderr.transform(const Utf8Decoder(allowMalformed: true)).listen(err.write).asFuture<void>();
  int code;
  try {
    code = await process.exitCode.timeout(timeout);
  } on TimeoutException {
    process.kill(ProcessSignal.sigkill);
    return ExecResult(exitCode: 124, stdout: out.toString(), stderr: '$err\nTimed out after ${timeout.inSeconds}s', elapsed: watch.elapsed, where: 'device');
  }
  await Future.wait([a, b]);
  return ExecResult(exitCode: code, stdout: out.toString(), stderr: err.toString(), elapsed: watch.elapsed, where: 'device');
}
