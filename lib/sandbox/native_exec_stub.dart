import '../env/environment.dart';

/// Native processes aren't available on this platform.
bool get nativeExecSupported => false;

String get nativeShellName => 'none';

Future<String?> appStorageDir() async => null;

Future<ExecResult> nativeExec(String command, {required String workingDirectory, required Duration timeout, Map<String, String>? env}) =>
    throw const EnvException('This device cannot run native processes.');
