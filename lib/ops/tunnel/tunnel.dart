import '../ssh_service.dart';
import 'tunnel_stub.dart' if (dart.library.io) 'tunnel_io.dart' as impl;

/// A local port on the phone that forwards to host:port as seen from a server.
abstract class Tunnel {
  String get serverId;
  String get remoteHost;
  int get remotePort;
  int get localPort;
  int get connections;
  int get bytesIn;
  int get bytesOut;
  DateTime get openedAt;
  Stream<void> get changes;
  Future<void> close();

  String get localUrl => 'http://127.0.0.1:$localPort';
}

bool get tunnelsSupported => impl.tunnelsSupported;

/// Opens a tunnel. [connect] returns the server's SSH connection (fresh
/// connections are reused by the pool).
Future<Tunnel> openTunnel({
  required String serverId,
  required Future<SshConnection> Function() connect,
  required String remoteHost,
  required int remotePort,
  int localPort = 0,
}) => impl.openTunnel(serverId: serverId, connect: connect, remoteHost: remoteHost, remotePort: remotePort, localPort: localPort);
