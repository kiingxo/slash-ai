/// Client for `slashd`, Slash's native server daemon, over an SSH channel.
///
/// JSON lines on stdin/stdout: requests carry an `id`; responses echo it.
/// Streaming methods answer with a stream id, then emit events until `end`.
library;

import 'dart:async';
import 'dart:convert';

import '../ssh_service.dart';

class SlashdError implements Exception {
  const SlashdError(this.code, this.message);

  final String code;
  final String message;

  bool get isConflict => code == 'conflict';
  bool get isPermissionDenied => code == 'permission_denied';

  @override
  String toString() => message;
}

class SlashdClient {
  SlashdClient._(this._channel) {
    _sub = _channel.stdout
        .cast<List<int>>()
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen(_onLine, onDone: _onClosed, onError: (Object _) => _onClosed());
  }

  /// Starts `slashd rpc` on the other end of [conn].
  static Future<SlashdClient> start(SshConnection conn, {String binary = r'$HOME/.slash/bin/slashd', bool sudo = false}) async {
    final ch = await conn.channel('${sudo ? 'sudo -n ' : ''}$binary rpc');
    return SlashdClient._(ch);
  }

  final ExecChannel _channel;
  late final StreamSubscription<String> _sub;
  final _pending = <int, Completer<Object?>>{};
  final _streams = <int, StreamController<Object?>>{};
  var _next = 1;
  var _closed = false;
  final _closedSignal = Completer<void>();

  bool get isClosed => _closed;

  /// Completes when the remote `slashd rpc` exits or the SSH channel drops.
  Future<void> get closed => _closedSignal.future;

  void _onLine(String line) {
    if (line.trim().isEmpty) return;
    final Object? msg;
    try {
      msg = jsonDecode(line);
    } on FormatException {
      return;
    }
    if (msg is! Map) return;
    final stream = msg['stream'];
    if (stream is int) {
      final c = _streams[stream];
      if (c == null) return;
      if (msg['end'] == true) {
        _streams.remove(stream);
        c.close();
      } else if (msg['error'] is Map) {
        final e = msg['error'] as Map;
        c.addError(SlashdError('${e['code']}', '${e['message']}'));
      } else {
        c.add(msg['event']);
      }
      return;
    }
    final id = msg['id'];
    if (id is! int) return;
    final done = _pending.remove(id);
    if (done == null) return;
    final err = msg['error'];
    if (err is Map) {
      done.completeError(SlashdError('${err['code']}', '${err['message']}'));
    } else {
      done.complete(msg['result']);
    }
  }

  void _onClosed() {
    if (_closed) return;
    _closed = true;
    _closedSignal.complete();
    for (final c in _pending.values) {
      c.completeError(const SlashdError('closed', 'slashd connection closed'));
    }
    _pending.clear();
    for (final s in _streams.values) {
      s.close();
    }
    _streams.clear();
  }

  int _send(String method, Map<String, Object?> params) {
    if (_closed) throw const SlashdError('closed', 'slashd connection closed');
    final id = _next++;
    _channel.write(utf8.encode('${jsonEncode({'id': id, 'method': method, 'params': params})}\n'));
    return id;
  }

  /// Calls [method] and returns its `result`.
  Future<Object?> call(String method, [Map<String, Object?> params = const {}, Duration timeout = const Duration(seconds: 60)]) {
    final id = _send(method, params);
    final c = _pending[id] = Completer<Object?>();
    return c.future.timeout(timeout, onTimeout: () {
      _pending.remove(id);
      throw SlashdError('timeout', '$method timed out after ${timeout.inSeconds}s');
    });
  }

  Future<Map<String, Object?>> callMap(String method, [Map<String, Object?> params = const {}, Duration timeout = const Duration(seconds: 60)]) async {
    final r = await call(method, params, timeout);
    return r is Map ? r.cast<String, Object?>() : <String, Object?>{};
  }

  /// Calls a streaming [method]; cancel the subscription to stop it.
  Stream<Object?> stream(String method, [Map<String, Object?> params = const {}]) {
    late StreamController<Object?> controller;
    int? streamId;
    controller = StreamController<Object?>(
      onListen: () async {
        try {
          final r = await call(method, params);
          final sid = r is Map ? r['stream'] : null;
          if (sid is! int) throw SlashdError('protocol', '$method did not return a stream');
          streamId = sid;
          _streams[sid] = controller;
        } catch (e) {
          controller.addError(e);
          unawaited(controller.close());
        }
      },
      onCancel: () {
        final sid = streamId;
        if (sid != null && _streams.remove(sid) != null && !_closed) {
          unawaited(call('cancel', {'stream': sid}).catchError((Object _) => null));
        }
      },
    );
    return controller.stream;
  }

  void close() {
    unawaited(_sub.cancel());
    _channel.close();
    _onClosed();
  }
}

/// slashd timestamps are integer Unix seconds.
DateTime? slashdTime(Object? ts) => ts is num ? DateTime.fromMillisecondsSinceEpoch((ts * 1000).round()) : null;

/// "14:02" today, "Mon 14:02" this week, else "3 Dec 14:02" (local time).
String slashdClock(Object? ts, {DateTime? now}) {
  final t = slashdTime(ts);
  if (t == null) return '';
  final n = now ?? DateTime.now();
  String two(int v) => v.toString().padLeft(2, '0');
  final hm = '${two(t.hour)}:${two(t.minute)}';
  if (t.year == n.year && t.month == n.month && t.day == n.day) return hm;
  if (n.difference(t).inDays < 6) return '${const ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'][t.weekday - 1]} $hm';
  return '${t.day} ${const ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'][t.month - 1]} $hm';
}
