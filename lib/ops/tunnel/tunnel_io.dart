import 'dart:async';
import 'dart:io';

import '../ssh_service.dart';
import 'tunnel.dart';

const tunnelsSupported = true;

Future<Tunnel> openTunnel({
  required String serverId,
  required Future<SshConnection> Function() connect,
  required String remoteHost,
  required int remotePort,
  int localPort = 0,
}) async {
  // Fail fast if the server can't reach the target.
  final probe = await (await connect()).forward(remoteHost, remotePort);
  unawaited(probe.close());
  // Loopback only: nothing else on the phone's network can use the tunnel.
  final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, localPort);
  return _IoTunnel(serverId, connect, remoteHost, remotePort, socket);
}

class _IoTunnel extends Tunnel {
  _IoTunnel(this.serverId, this._connect, this.remoteHost, this.remotePort, this._server) {
    _sub = _server.listen(_accept);
  }

  @override
  final String serverId;
  final Future<SshConnection> Function() _connect;
  @override
  final String remoteHost;
  @override
  final int remotePort;
  final ServerSocket _server;
  late final StreamSubscription<Socket> _sub;
  final _live = <Socket>{};
  final _changes = StreamController<void>.broadcast();
  @override
  final DateTime openedAt = DateTime.now();
  @override
  int bytesIn = 0;
  @override
  int bytesOut = 0;

  @override
  int get localPort => _server.port;
  @override
  int get connections => _live.length;
  @override
  Stream<void> get changes => _changes.stream;

  Future<void> _accept(Socket client) async {
    _live.add(client);
    _changes.add(null);
    try {
      final remote = await (await _connect()).forward(remoteHost, remotePort);
      final up = client.listen(
        (data) {
          bytesOut += data.length;
          remote.sink.add(data);
        },
        onDone: () => unawaited(remote.close()),
        onError: (Object _) => remote.destroy(),
        cancelOnError: true,
      );
      final down = remote.stream.listen(
        (data) {
          bytesIn += data.length;
          client.add(data);
          _changes.add(null);
        },
        onDone: () => unawaited(client.close()),
        onError: (Object _) => client.destroy(),
        cancelOnError: true,
      );
      await Future.any([remote.done, client.done.catchError((Object _) {})]);
      await up.cancel();
      await down.cancel();
    } on Object {
      client.destroy();
    } finally {
      _live.remove(client);
      _changes.add(null);
    }
  }

  @override
  Future<void> close() async {
    await _sub.cancel();
    await _server.close();
    for (final c in _live.toList()) {
      c.destroy();
    }
    _live.clear();
    _changes.add(null);
    await _changes.close();
  }
}
