import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// The iOS TLS pinning code hashes `header + rawKey`, with one hand-written
/// SubjectPublicKeyInfo header per key type. A wrong header shows up only as a
/// correctly pinned host that refuses every connection, and only on iOS, so the
/// Swift unit tests (which need a Mac) are not enough to keep it right.
///
/// The values below are the exact prefixes `openssl pkey -pubout -outform DER`
/// emits. Up to 1.11.1 the RSA-2048 header was `30530d…034200` (wrong) and
/// RSA-3072 had none.
void main() {
  const expected = {
    'rsa2048Header': '30820122300d06092a864886f70d01010105000382010f00',
    'rsa3072Header': '308201a2300d06092a864886f70d01010105000382018f00',
    'rsa4096Header': '30820222300d06092a864886f70d01010105000382020f00',
    'ecP256Header': '3059301306072a8648ce3d020106082a8648ce3d030107034200',
    'ecP384Header': '3076301006072a8648ce3d020106052b81040022036200',
  };

  String read(String path) {
    final f = File(path).existsSync() ? File(path) : File('../$path');
    return f.readAsStringSync();
  }

  test('iOS SPKI headers match openssl', () {
    final src = read(
        'ios/native_workmanager/Sources/native_workmanager/KMPBridge.swift');
    for (final entry in expected.entries) {
      final match =
          RegExp('${entry.key} = hex\\("([0-9a-f]+)"\\)').firstMatch(src);
      expect(match, isNotNull,
          reason: '${entry.key} missing in KMPBridge.swift');
      expect(match!.group(1), entry.value, reason: entry.key);
    }
  });

  test('iOS SPKI header is chosen by exact raw key size', () {
    final src = read(
        'ios/native_workmanager/Sources/native_workmanager/KMPBridge.swift');
    for (final size in ['270', '398', '526', '65', '97']) {
      expect(src, contains('case $size: return'), reason: 'size $size');
    }
    // Ranges were how the wrong header slipped through for nearby sizes.
    expect(src, isNot(contains('case 260...280')));
  });
}
