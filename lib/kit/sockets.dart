/// TLS and TCP checks. Native only (dart:io); the web build stubs them.
library;

export 'sockets_stub.dart' if (dart.library.io) 'sockets_io.dart';
