import '../ssh_service.dart';
import 'tunnel.dart';

const tunnelsSupported = false;

Future<Tunnel> openTunnel({
  required String serverId,
  required Future<SshConnection> Function() connect,
  required String remoteHost,
  required int remotePort,
  int localPort = 0,
}) => throw UnsupportedError('Tunnels need the mobile or desktop app.');
