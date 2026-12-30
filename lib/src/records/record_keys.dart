// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

/// A writer's public signing key: Ed25519, 32 bytes. Separate from its
/// connection key (connection.md, "Settled in review" 2).
final class SigningKey {
  /// Wraps [bytes], exactly [length] of them.
  SigningKey(List<int> bytes) : bytes = Uint8List.fromList(bytes) {
    if (bytes.length != length) {
      throw ArgumentError.value(bytes.length, 'bytes', 'must be $length bytes');
    }
  }

  /// How many bytes a key has.
  static const length = 32;

  /// The key's bytes. Not to be changed.
  final Uint8List bytes;

  @override
  bool operator ==(Object other) =>
      other is SigningKey && _equal(other.bytes, bytes);

  @override
  int get hashCode => Object.hashAll(bytes);
}

/// A writer's signing key pair, which signs the records it writes.
final class SigningKeyPair {
  SigningKeyPair._(this._pair, this.publicKey);

  /// A new, random key pair.
  static Future<SigningKeyPair> generate() async =>
      _from(await Ed25519().newKeyPair());

  /// The key pair whose private key is the 32-byte [seed].
  static Future<SigningKeyPair> fromSeed(List<int> seed) async {
    if (seed.length != 32) {
      throw ArgumentError.value(seed.length, 'seed', 'must be 32 bytes');
    }
    return _from(await Ed25519().newKeyPairFromSeed(seed));
  }

  static Future<SigningKeyPair> _from(SimpleKeyPair pair) async =>
      SigningKeyPair._(pair, SigningKey((await pair.extractPublicKey()).bytes));

  final SimpleKeyPair _pair;

  /// The public half, which the other members check records against.
  final SigningKey publicKey;

  /// Signs [message].
  Future<Uint8List> sign(List<int> message) async =>
      Uint8List.fromList((await Ed25519().sign(message, keyPair: _pair)).bytes);
}

/// Whether [signature] is [key]'s over [message].
Future<bool> verifySignature(
  List<int> message,
  List<int> signature,
  SigningKey key,
) => Ed25519().verify(
  message,
  signature: Signature(
    signature,
    publicKey: SimplePublicKey(key.bytes, type: KeyPairType.ed25519),
  ),
);

/// Which engram key sealed a record: 16 bytes, as 06 says.
final class KeyId {
  /// Wraps [bytes], exactly [length] of them.
  KeyId(List<int> bytes) : bytes = Uint8List.fromList(bytes) {
    if (bytes.length != length) {
      throw ArgumentError.value(bytes.length, 'bytes', 'must be $length bytes');
    }
  }

  /// How many bytes an ID has.
  static const length = 16;

  /// The ID's bytes. Not to be changed.
  final Uint8List bytes;

  @override
  bool operator ==(Object other) =>
      other is KeyId && _equal(other.bytes, bytes);

  @override
  int get hashCode => Object.hashAll(bytes);
}

/// An engram's symmetric key, which every member seals records with, and its
/// ID (06, "What a decryption key is").
final class EngramKey {
  /// The key [secret], 32 bytes, known as [id].
  EngramKey(this.id, List<int> secret) : secret = Uint8List.fromList(secret) {
    if (secret.length != 32) {
      throw ArgumentError.value(secret.length, 'secret', 'must be 32 bytes');
    }
  }

  /// A new, random key.
  factory EngramKey.generate() {
    final random = Random.secure();
    List<int> bytes(int n) => [for (var i = 0; i < n; i++) random.nextInt(256)];
    return EngramKey(KeyId(bytes(KeyId.length)), bytes(32));
  }

  /// Its ID, which records name.
  final KeyId id;

  /// The key itself. Not to be changed, or shown.
  final Uint8List secret;
}

bool _equal(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
