import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:slash/ops/ssh_service.dart';

void main() {
  final bytes = utf8.encode('SHA256:3UHIi5WiuYBHQ0r17Kx/FK3540gIJarWuR/1vCYh/J0');
  final legacy = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join(':');

  test('shows the fingerprint the way ssh-keygen prints it', () {
    expect(hostKeyFingerprint(bytes), 'SHA256:3UHIi5WiuYBHQ0r17Kx/FK3540gIJarWuR/1vCYh/J0');
  });

  test('raw digests fall back to hex', () {
    expect(hostKeyFingerprint([0xab, 0x01]), 'ab:01');
  });

  test('accepts pins saved in either form, rejects others', () {
    expect(pinMatches('SHA256:3UHIi5WiuYBHQ0r17Kx/FK3540gIJarWuR/1vCYh/J0', bytes), isTrue);
    expect(pinMatches(legacy, bytes), isTrue);
    expect(pinMatches('SHA256:somethingElse', bytes), isFalse);
  });
}
