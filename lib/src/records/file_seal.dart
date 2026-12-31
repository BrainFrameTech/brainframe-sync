// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

/// Naming and sealing files for the wire (records-and-files.md, question 7).
///
/// A file is named by a keyed hash of its SHA-256, so a peer without the
/// engram key can't tell whether the engram holds a file it knows. Its bytes
/// are sealed in pieces with the STREAM construction, as `age` does: a key
/// of its own from the engram key and a random salt, and each piece's nonce
/// its number in the file and whether it is the last. A file cut short,
/// reordered, padded or spliced from another is caught piece by piece.
///
/// Every peer cuts a file at the same places, [filePiece] bytes apart, and
/// numbers pieces from the file's start. So a broken transfer can pick up at
/// a piece boundary from any sender, under a new salt.
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import '../connection/connection.dart' show maxSyncMessage;
import 'record_keys.dart';

/// The bytes of a file in one piece, before sealing: one sync message, less
/// its type and number bytes and the tag sealing adds.
const filePiece = maxSyncMessage - 2 - fileTag;

/// The bytes sealing adds to a piece.
const fileTag = 16;

/// The bytes of a file's salt.
const fileSaltLength = 16;

/// What a file is called on the wire: a keyed hash of its SHA-256.
final class FileName {
  /// Wraps [bytes], exactly [length] of them.
  FileName(List<int> bytes) : bytes = Uint8List.fromList(bytes) {
    if (bytes.length != length) {
      throw ArgumentError.value(bytes.length, 'bytes', 'must be $length bytes');
    }
  }

  /// How many bytes a name has.
  static const length = 32;

  /// The name's bytes. Not to be changed.
  final Uint8List bytes;

  @override
  bool operator ==(Object other) {
    if (other is! FileName) return false;
    for (var i = 0; i < length; i++) {
      if (other.bytes[i] != bytes[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hashAll(bytes);

  @override
  String toString() =>
      bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
}

/// The name, under [key], of the file whose SHA-256 is [sha256].
Future<FileName> fileName(EngramKey key, List<int> sha256) async {
  if (sha256.length != 32) {
    throw ArgumentError.value(sha256.length, 'sha256', 'must be 32 bytes');
  }
  final nameKey = await _derive(key, const [], _nameInfo);
  final mac = await Hmac.sha256().calculateMac(sha256, secretKey: nameKey);
  return FileName(mac.bytes);
}

/// How many pieces a file of [size] bytes is sealed in: one at least, so an
/// empty file still has a last piece.
int pieceCount(int size) {
  _checkSize(size);
  return size == 0 ? 1 : (size + filePiece - 1) ~/ filePiece;
}

/// How many bytes piece [number] of a file of [size] bytes holds, before
/// sealing.
int pieceLength(int size, int number) {
  final count = pieceCount(size);
  if (number < 0 || number >= count) {
    throw RangeError.range(number, 0, count - 1, 'number');
  }
  return number < count - 1 ? filePiece : size - number * filePiece;
}

/// The piece to pick up at for a receiver holding the first [held] bytes of
/// a file of [size] bytes, or null if [held] isn't on a piece boundary. A
/// receiver holding the whole file is at [pieceCount]: nothing to send.
/// One holding none of an empty file is at 0, its one empty piece.
int? pieceAfter(int held, int size) {
  _checkSize(size);
  if (held == size) return held == 0 ? 0 : pieceCount(size);
  if (held < 0 || held > size || held % filePiece != 0) return null;
  return held ~/ filePiece;
}

/// Seals one file's pieces for sending, each once, in order.
///
/// Sealing two pieces under one number would break the encryption, so a
/// sealer keeps its own count, and sending a piece again takes a new sealer,
/// with a new salt.
final class FileSealer {
  FileSealer._(this.salt, this.size, this._key, this._next);

  /// Starts sealing the file called [name], of [size] bytes, under [key], at
  /// piece [from], with a new random salt; [salt] is for tests.
  static Future<FileSealer> start(
    EngramKey key,
    FileName name,
    int size, {
    int from = 0,
    List<int>? salt,
  }) async {
    if (from < 0 || from >= pieceCount(size)) {
      throw RangeError.range(from, 0, pieceCount(size) - 1, 'from');
    }
    final chosen = Uint8List.fromList(
      salt ?? [for (var i = 0; i < fileSaltLength; i++) _random.nextInt(256)],
    );
    if (chosen.length != fileSaltLength) {
      throw ArgumentError.value(
        chosen.length,
        'salt',
        'must be $fileSaltLength bytes',
      );
    }
    return FileSealer._(chosen, size, await _fileKey(key, name, chosen), from);
  }

  /// The salt, which the receiver needs before the first piece.
  final Uint8List salt;

  /// The file's size in bytes.
  final int size;

  final SecretKey _key;

  int _next;

  /// The number of the piece [sealNext] seals; [pieceCount] once all are.
  int get next => _next;

  /// The next piece sealed: [plain] must be exactly its [pieceLength] bytes.
  Future<Uint8List> sealNext(List<int> plain) async {
    final number = _next;
    if (number == pieceCount(size)) {
      throw StateError('Every piece is sealed.');
    }
    final length = pieceLength(size, number);
    if (plain.length != length) {
      throw ArgumentError.value(
        plain.length,
        'plain',
        'must be $length bytes for piece $number',
      );
    }
    // Taken before waiting, so no two calls share a number.
    _next++;
    final box = await _cipher.encrypt(
      plain,
      secretKey: _key,
      nonce: _nonce(number, last: number == pieceCount(size) - 1),
    );
    return Uint8List(length + fileTag)
      ..setAll(0, box.cipherText)
      ..setAll(length, box.mac.bytes);
  }
}

/// Opens one file's sealed pieces as they arrive.
final class FileOpener {
  FileOpener._(this.size, this._key);

  /// Starts opening the file called [name], of [size] bytes, sealed under
  /// [key] with [salt].
  static Future<FileOpener> start(
    EngramKey key,
    FileName name,
    int size,
    List<int> salt,
  ) async {
    _checkSize(size);
    if (salt.length != fileSaltLength) {
      throw const FileSealError('A salt of the wrong length.');
    }
    return FileOpener._(size, await _fileKey(key, name, salt));
  }

  /// The file's size in bytes.
  final int size;

  final SecretKey _key;

  /// Piece [number] opened, or a [FileSealError] if it isn't that piece of
  /// this file. Its length is checked before anything is decrypted.
  Future<Uint8List> open(int number, Uint8List sealed) async {
    if (number < 0 || number >= pieceCount(size)) {
      throw const FileSealError('A piece past the end of the file.');
    }
    final length = pieceLength(size, number);
    if (sealed.length != length + fileTag) {
      throw const FileSealError('A piece of the wrong length.');
    }
    try {
      final plain = await _cipher.decrypt(
        SecretBox(
          Uint8List.sublistView(sealed, 0, length),
          nonce: _nonce(number, last: number == pieceCount(size) - 1),
          mac: Mac(Uint8List.sublistView(sealed, length)),
        ),
        secretKey: _key,
      );
      return Uint8List.fromList(plain);
    } on SecretBoxAuthenticationError {
      throw const FileSealError('A piece that does not open.');
    }
  }
}

/// A sealed piece that isn't what it should be.
final class FileSealError implements Exception {
  /// Says what was wrong, in [message].
  const FileSealError(this.message);

  /// What was wrong.
  final String message;

  @override
  String toString() => 'FileSealError: $message';
}

final _random = Random.secure();
final _cipher = Chacha20.poly1305Aead();
final _hkdf = Hkdf(hmac: Hmac.sha256(), outputLength: 32);

// Each use of the engram key gets a key of its own, apart from record bodies.
final _nameInfo = utf8.encode('brainframe-sync file name v0');
final _fileInfo = utf8.encode('brainframe-sync file v0');

Future<SecretKey> _derive(EngramKey key, List<int> salt, List<int> info) =>
    _hkdf.deriveKey(secretKey: SecretKey(key.secret), nonce: salt, info: info);

// The name goes into the key, so pieces of one file never open as another's.
Future<SecretKey> _fileKey(EngramKey key, FileName name, List<int> salt) =>
    _derive(key, salt, [..._fileInfo, ...name.bytes]);

// As in age: the piece's number in 11 bytes, big-endian, then 1 if last.
List<int> _nonce(int number, {required bool last}) {
  final nonce = Uint8List(12);
  ByteData.sublistView(nonce).setUint64(3, number);
  nonce[11] = last ? 1 : 0;
  return nonce;
}

void _checkSize(int size) {
  if (size < 0) throw ArgumentError.value(size, 'size', 'must not be negative');
}
