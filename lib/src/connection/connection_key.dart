// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

/// The public half of a peer's connection key: who a peer is on the line.
///
/// It is an X25519 key, separate from the key that signs records.
final class ConnectionKey implements Comparable<ConnectionKey> {
  /// Copies [bytes], which must be [length] long.
  ConnectionKey(List<int> bytes)
    : bytes = Uint8List.fromList(bytes).asUnmodifiableView() {
    if (bytes.length != length) {
      throw ArgumentError.value(bytes.length, 'bytes', 'must be $length long');
    }
  }

  /// The size of every key, in bytes.
  static const length = 32;

  /// Reads a key written as [toString] writes it: 64 hexadecimal digits.
  ///
  /// Throws a [FormatException] for anything else.
  factory ConnectionKey.parse(String hex) {
    final digits = hex.trim();
    if (digits.length != length * 2 ||
        !RegExp(r'^[0-9a-fA-F]+$').hasMatch(digits)) {
      throw const FormatException('A key is 64 hexadecimal digits.');
    }
    return ConnectionKey([
      for (var i = 0; i < digits.length; i += 2)
        int.parse(digits.substring(i, i + 2), radix: 16),
    ]);
  }

  /// The key itself, read-only.
  final Uint8List bytes;

  @override
  bool operator ==(Object other) {
    if (other is! ConnectionKey) return false;
    for (var i = 0; i < length; i++) {
      if (bytes[i] != other.bytes[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hashAll(bytes);

  /// Orders keys by their bytes, first byte first, each read as unsigned.
  ///
  /// Both ends of a connection must agree on which key is lower, so this
  /// order is part of the protocol.
  @override
  int compareTo(ConnectionKey other) {
    for (var i = 0; i < length; i++) {
      final difference = bytes[i] - other.bytes[i];
      if (difference != 0) return difference;
    }
    return 0;
  }

  @override
  String toString() =>
      bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
}

/// Both halves of a connection key. The private half never leaves its peer.
final class ConnectionKeyPair {
  ConnectionKeyPair._(this._pair, this.publicKey);

  /// Makes a new random key pair.
  static Future<ConnectionKeyPair> generate() async =>
      _from(await X25519().newKeyPair());

  /// Restores a key pair from [privateKey], as [extractPrivateKey] gave it.
  static Future<ConnectionKeyPair> fromPrivateKey(List<int> privateKey) async {
    if (privateKey.length != ConnectionKey.length) {
      // Reports the length only, so a private key can't reach a log.
      throw ArgumentError.value(
        privateKey.length,
        'privateKey',
        'must be ${ConnectionKey.length} bytes long',
      );
    }
    return _from(await X25519().newKeyPairFromSeed(privateKey));
  }

  static Future<ConnectionKeyPair> _from(SimpleKeyPair pair) async =>
      ConnectionKeyPair._(
        pair,
        ConnectionKey((await pair.extractPublicKey()).bytes),
      );

  final SimpleKeyPair _pair;

  /// The half other peers may know.
  final ConnectionKey publicKey;

  /// The private half, for the app to store. Anyone who has it can connect as
  /// this peer.
  Future<Uint8List> extractPrivateKey() async =>
      Uint8List.fromList(await _pair.extractPrivateKeyBytes());

  /// The secret that only the holders of these two key pairs can work out.
  ///
  /// Returns null if [other] is one of the few keys that give the same result
  /// for everyone. No honest peer has one.
  Future<Uint8List?> sharedSecret(ConnectionKey other) async {
    final secret = await X25519().sharedSecretKey(
      keyPair: _pair,
      remotePublicKey: SimplePublicKey(other.bytes, type: KeyPairType.x25519),
    );
    final bytes = Uint8List.fromList(await secret.extractBytes());
    final combined = bytes.fold(0, (all, byte) => all | byte);
    return combined == 0 ? null : bytes;
  }

  @override
  String toString() => 'ConnectionKeyPair($publicKey)';
}
