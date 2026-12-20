// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:typed_data';

import 'package:brainframe_sync/src/connection/connection_key.dart';
import 'package:test/test.dart';

void main() {
  test('keys with the same bytes are equal', () {
    final key = ConnectionKey(List.filled(32, 7));
    expect(key, ConnectionKey(List.filled(32, 7)));
    expect(key.hashCode, ConnectionKey(List.filled(32, 7)).hashCode);
    expect(key, isNot(ConnectionKey(List.filled(32, 8))));
    expect(key, isNot('07' * 32));
    expect('$key', '07' * 32);
  });

  test('a key cannot change after it is made', () {
    final source = Uint8List(32);
    final key = ConnectionKey(source);
    source[0] = 1;
    expect(key.bytes[0], 0);
    expect(() => key.bytes[0] = 1, throwsUnsupportedError);
  });

  test('keys of the wrong length are refused', () {
    expect(() => ConnectionKey(Uint8List(31)), throwsArgumentError);
    expect(
      ConnectionKeyPair.fromPrivateKey(Uint8List(33)),
      throwsArgumentError,
    );
  });

  test('a stored private key restores the same pair', () async {
    final pair = await ConnectionKeyPair.generate();
    final restored = await ConnectionKeyPair.fromPrivateKey(
      await pair.extractPrivateKey(),
    );
    expect(restored.publicKey, pair.publicKey);
  });

  test('printing a pair shows only the public key', () async {
    final pair = await ConnectionKeyPair.fromPrivateKey(List.filled(32, 7));
    expect('$pair', 'ConnectionKeyPair(${pair.publicKey})');
  });

  // RFC 7748, section 6.1.
  test('matches the published X25519 example', () async {
    List<int> hex(String text) => [
      for (var i = 0; i < text.length; i += 2)
        int.parse(text.substring(i, i + 2), radix: 16),
    ];
    final alice = await ConnectionKeyPair.fromPrivateKey(
      hex('77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a'),
    );
    final bob = ConnectionKey(
      hex('de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f'),
    );
    expect(
      '${alice.publicKey}',
      '8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a',
    );
    expect(
      await alice.sharedSecret(bob),
      hex('4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742'),
    );
  });
}
