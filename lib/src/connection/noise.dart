// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

/// The Noise handshake that proves who is at each end of a connection, and the
/// encryption that follows it.
///
/// This follows the Noise Protocol Framework, revision 34
/// (https://noiseprotocol.org/noise.html), for one protocol only:
/// `Noise_IK_25519_ChaChaPoly_SHA256`. The method names `mixHash`, `mixKey`,
/// `encryptAndHash`, `decryptAndHash` and `split` are the specification's, so
/// the two can be read side by side. The primitives come from
/// `package:cryptography`. `docs/design/connection.md` explains the choices.
///
/// The handshake has two messages:
///
/// 1. The caller sends a one-time key, then its own key, encrypted so that only
///    the peer it is calling can read it.
/// 2. That peer answers with a one-time key of its own.
///
/// Both ends mix every key and message into one running state, so they get the
/// same encryption keys only if they agree on all of it.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import 'connection_key.dart';

/// A message that could not be read, or a connection that has already failed.
///
/// It gives no reason, because the other end must not learn one.
final class NoiseException implements Exception {
  /// Creates the exception.
  const NoiseException();

  @override
  String toString() => 'NoiseException: the message could not be read';
}

/// The bytes that encryption adds, which prove a message wasn't altered.
const noiseTagLength = 16;

/// The largest message Noise allows, encrypted.
const noiseMaxMessage = 65535;

/// The largest content of one message after the handshake.
const noiseMaxPlaintext = noiseMaxMessage - noiseTagLength;

/// The caller's side of a handshake.
final class IkInitiator {
  IkInitiator._(this._state, this._local, this._ephemeral, this.message);

  /// Starts a call from [local] to the peer that holds [remote].
  ///
  /// Throws a [NoiseException] if [remote] is [local]'s own key: a peer never
  /// calls itself.
  ///
  /// Both ends must give the same [prologue], which is never sent. A [payload]
  /// can be recorded and sent again by anyone, so it must not matter if it is.
  /// Only tests may pass [ephemeral]: using one twice breaks the encryption.
  static Future<IkInitiator> start({
    required ConnectionKeyPair local,
    required ConnectionKey remote,
    required List<int> prologue,
    List<int> payload = const [],
    ConnectionKeyPair? ephemeral,
  }) async {
    if (remote == local.publicKey) throw const NoiseException();
    final oneTime = ephemeral ?? await ConnectionKeyPair.generate();
    final state = _SymmetricState();
    await state.mixHash(prologue);
    await state.mixHash(remote.bytes);

    await state.mixHash(oneTime.publicKey.bytes);
    await state.mixSecret(oneTime, remote);
    final identity = await state.encryptAndHash(local.publicKey.bytes);
    await state.mixSecret(local, remote);
    final content = await state.encryptAndHash(payload);
    return IkInitiator._(
      state,
      local,
      oneTime,
      _join([oneTime.publicKey.bytes, identity, content]),
    );
  }

  final _SymmetricState _state;
  final ConnectionKeyPair _local;
  final ConnectionKeyPair _ephemeral;
  var _finished = false;

  /// The first message, to send to the other peer.
  final Uint8List message;

  /// Reads the other peer's [answer], which proves that it holds its key.
  ///
  /// Can be called once. Throws a [NoiseException] if the answer is not a valid
  /// reply to [message].
  Future<({NoiseSession session, Uint8List payload})> finish(
    Uint8List answer,
  ) async {
    if (_finished) throw StateError('This handshake is already finished.');
    _finished = true;
    _checkLength(answer, ConnectionKey.length + noiseTagLength);
    final oneTime = ConnectionKey(
      Uint8List.sublistView(answer, 0, ConnectionKey.length),
    );
    await _state.mixHash(oneTime.bytes);
    await _state.mixSecret(_ephemeral, oneTime);
    await _state.mixSecret(_local, oneTime);
    final payload = await _state.decryptAndHash(
      Uint8List.sublistView(answer, ConnectionKey.length),
    );
    final (sending, receiving) = await _state.split();
    return (
      session: NoiseSession._(sending, receiving, _state.hash),
      payload: payload,
    );
  }
}

/// The side of a handshake that is being called.
final class IkResponder {
  IkResponder._(this._state, this._callerOneTime, this.caller, this.payload);

  /// Reads a caller's first [message] with [local]'s key.
  ///
  /// Throws a [NoiseException] if the message was meant for another peer, has a
  /// different [prologue], isn't a handshake at all, or comes from [local]'s
  /// own key. A peer can reach itself, through its own discovery announcement
  /// or a route that loops back, and must not mistake itself for another peer.
  static Future<IkResponder> read({
    required ConnectionKeyPair local,
    required List<int> prologue,
    required Uint8List message,
  }) async {
    const identityEnd = ConnectionKey.length * 2 + noiseTagLength;
    _checkLength(message, identityEnd + noiseTagLength);
    final oneTime = ConnectionKey(
      Uint8List.sublistView(message, 0, ConnectionKey.length),
    );
    final state = _SymmetricState();
    await state.mixHash(prologue);
    await state.mixHash(local.publicKey.bytes);

    await state.mixHash(oneTime.bytes);
    await state.mixSecret(local, oneTime);
    final caller = ConnectionKey(
      await state.decryptAndHash(
        Uint8List.sublistView(message, ConnectionKey.length, identityEnd),
      ),
    );
    if (caller == local.publicKey) throw const NoiseException();
    await state.mixSecret(local, caller);
    final payload = await state.decryptAndHash(
      Uint8List.sublistView(message, identityEnd),
    );
    return IkResponder._(state, oneTime, caller, payload);
  }

  final _SymmetricState _state;
  final ConnectionKey _callerOneTime;
  var _answered = false;

  /// The key of whoever wrote the first message.
  ///
  /// They may not be the one calling now, because a recorded message can be
  /// sent again. Only a message that [NoiseSession.decrypt] accepts proves that.
  final ConnectionKey caller;

  /// What the caller sent with its first message. The same warning applies.
  final Uint8List payload;

  /// Accepts the call. Until this, nothing has been revealed to the caller.
  ///
  /// Can be called once. Only tests may pass [ephemeral].
  Future<({NoiseSession session, Uint8List message})> answer({
    List<int> payload = const [],
    ConnectionKeyPair? ephemeral,
  }) async {
    if (_answered) throw StateError('This call is already answered.');
    _answered = true;
    final oneTime = ephemeral ?? await ConnectionKeyPair.generate();
    await _state.mixHash(oneTime.publicKey.bytes);
    await _state.mixSecret(oneTime, _callerOneTime);
    await _state.mixSecret(oneTime, caller);
    final content = await _state.encryptAndHash(payload);
    final (receiving, sending) = await _state.split();
    return (
      session: NoiseSession._(sending, receiving, _state.hash),
      message: _join([oneTime.publicKey.bytes, content]),
    );
  }
}

/// An encrypted conversation, after a handshake.
///
/// Messages must arrive complete and in the order they were encrypted. One that
/// is missing, repeated, reordered or altered can't be read, and ends the
/// session.
final class NoiseSession {
  NoiseSession._(this._sending, this._receiving, this.handshakeHash);

  final _CipherState _sending;
  final _CipherState _receiving;
  var _failed = false;

  /// A value unique to this session, the same at both ends.
  final Uint8List handshakeHash;

  /// Encrypts [plaintext], at most [noiseMaxPlaintext] bytes.
  ///
  /// Send the results in the order of the calls.
  Future<Uint8List> encrypt(List<int> plaintext) {
    if (plaintext.length > noiseMaxPlaintext) {
      throw ArgumentError.value(
        plaintext.length,
        'plaintext',
        'must be at most $noiseMaxPlaintext bytes long',
      );
    }
    if (_failed) throw const NoiseException();
    return _sending.encrypt(plaintext, const []);
  }

  /// Decrypts the next [message].
  ///
  /// Throws a [NoiseException] if it can't be read. Every later call to this or
  /// to [encrypt] then throws one too.
  Future<Uint8List> decrypt(Uint8List message) async {
    if (_failed) throw const NoiseException();
    try {
      final plaintext = await _receiving.decrypt(message, const []);
      // An earlier message may have failed while this one was being read.
      if (_failed) throw const NoiseException();
      return plaintext;
    } on NoiseException {
      _failed = true;
      rethrow;
    }
  }
}

/// The state both ends build up during a handshake.
final class _SymmetricState {
  // Noise starts both from the protocol's name, which is exactly one hash long.
  static final _name = ascii.encode('Noise_IK_25519_ChaChaPoly_SHA256');

  Uint8List hash = _name;
  Uint8List _chainingKey = _name;
  late _CipherState _cipher;

  Future<void> mixHash(List<int> data) async {
    final digest = await Sha256().hash(_join([hash, data]));
    hash = Uint8List.fromList(digest.bytes);
  }

  /// Mixes in the secret shared by [local] and [remote].
  Future<void> mixSecret(ConnectionKeyPair local, ConnectionKey remote) async {
    final secret = await local.sharedSecret(remote);
    if (secret == null) throw const NoiseException();
    final (chainingKey, key) = await _derive(secret);
    _chainingKey = chainingKey;
    _cipher = _CipherState(key);
  }

  Future<Uint8List> encryptAndHash(List<int> plaintext) async {
    final ciphertext = await _cipher.encrypt(plaintext, hash);
    await mixHash(ciphertext);
    return ciphertext;
  }

  Future<Uint8List> decryptAndHash(Uint8List ciphertext) async {
    final plaintext = await _cipher.decrypt(ciphertext, hash);
    await mixHash(ciphertext);
    return plaintext;
  }

  /// The two ciphers for after the handshake: the caller's, then the other's.
  Future<(_CipherState, _CipherState)> split() async {
    final (first, second) = await _derive(const []);
    return (_CipherState(first), _CipherState(second));
  }

  /// Noise's `HKDF` with two outputs.
  Future<(Uint8List, Uint8List)> _derive(List<int> input) async {
    final secret = await _hmac(_chainingKey, input);
    final first = await _hmac(secret, const [1]);
    return (first, await _hmac(secret, [...first, 2]));
  }

  static Future<Uint8List> _hmac(List<int> key, List<int> data) async {
    final mac = await Hmac.sha256().calculateMac(
      data,
      secretKey: SecretKey(key),
    );
    return Uint8List.fromList(mac.bytes);
  }
}

/// One direction's key, and how many messages it has encrypted.
final class _CipherState {
  _CipherState(List<int> key) : _key = SecretKey(key);

  static final _cipher = Chacha20.poly1305Aead();

  final SecretKey _key;

  // Encrypting two messages with one number would break the encryption, so each
  // call takes its number before it waits for anything. At a million messages a
  // second, running out would take 292,000 years.
  var _count = 0;

  Uint8List _nextNonce() =>
      Uint8List(12)..buffer.asByteData().setUint64(4, _count++, Endian.little);

  Future<Uint8List> encrypt(List<int> plaintext, List<int> bound) async {
    final box = await _cipher.encrypt(
      plaintext,
      secretKey: _key,
      nonce: _nextNonce(),
      aad: bound,
    );
    return _join([box.cipherText, box.mac.bytes]);
  }

  Future<Uint8List> decrypt(Uint8List message, List<int> bound) async {
    _checkLength(message, noiseTagLength);
    final end = message.length - noiseTagLength;
    final box = SecretBox(
      Uint8List.sublistView(message, 0, end),
      nonce: _nextNonce(),
      mac: Mac(Uint8List.sublistView(message, end)),
    );
    try {
      return Uint8List.fromList(
        await _cipher.decrypt(box, secretKey: _key, aad: bound),
      );
    } on SecretBoxAuthenticationError {
      throw const NoiseException();
    }
  }
}

void _checkLength(Uint8List message, int least) {
  if (message.length < least || message.length > noiseMaxMessage) {
    throw const NoiseException();
  }
}

Uint8List _join(List<List<int>> parts) {
  final builder = BytesBuilder(copy: false);
  parts.forEach(builder.add);
  return builder.toBytes();
}
