// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:typed_data';

/// A note's identity: the 16 bytes of its ULID, which BrainFrame also hands
/// to `crdt_lf` as the document ID.
final class DocumentId implements Comparable<DocumentId> {
  /// Wraps [bytes], exactly [length] of them.
  DocumentId(List<int> bytes) : bytes = Uint8List.fromList(bytes) {
    if (bytes.length != length) {
      throw ArgumentError.value(bytes.length, 'bytes', 'must be $length bytes');
    }
  }

  /// Reads a ULID's 26 characters of Crockford base32, in either case.
  factory DocumentId.parseUlid(String ulid) {
    final text = ulid.trim().toUpperCase();
    if (text.length != 26) {
      throw const FormatException('A ULID is 26 characters.');
    }
    var value = BigInt.zero;
    for (final unit in text.codeUnits) {
      final digit = _alphabet.indexOf(String.fromCharCode(unit));
      if (digit < 0) throw const FormatException('Not a ULID character.');
      value = (value << 5) | BigInt.from(digit);
    }
    // 26 characters hold 130 bits; a ULID uses the low 128.
    if (value >> 128 != BigInt.zero) {
      throw const FormatException(
        'A ULID is at most 7ZZZZZZZZZZZZZZZZZZZZZZZZZ.',
      );
    }
    final bytes = Uint8List(length);
    for (var i = length - 1; i >= 0; i--) {
      bytes[i] = (value & BigInt.from(0xff)).toInt();
      value >>= 8;
    }
    return DocumentId(bytes);
  }

  /// How many bytes an ID has.
  static const length = 16;

  static const _alphabet = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';

  /// The ID's bytes. Not to be changed.
  final Uint8List bytes;

  /// The ULID, in upper case, as BrainFrame writes it.
  String toUlid() {
    var value = BigInt.zero;
    for (final byte in bytes) {
      value = (value << 8) | BigInt.from(byte);
    }
    final out = List.filled(26, '0');
    for (var i = 25; i >= 0; i--) {
      out[i] = _alphabet[(value & BigInt.from(31)).toInt()];
      value >>= 5;
    }
    return out.join();
  }

  @override
  bool operator ==(Object other) =>
      other is DocumentId && _equal(other.bytes, bytes);

  @override
  int get hashCode => Object.hashAll(bytes);

  /// Orders IDs by their bytes, the order a note index lists notes in, and
  /// that of their ULIDs too.
  @override
  int compareTo(DocumentId other) {
    for (var i = 0; i < length; i++) {
      final difference = bytes[i] - other.bytes[i];
      if (difference != 0) return difference;
    }
    return 0;
  }

  @override
  String toString() => 'DocumentId(${toUlid()})';
}

bool _equal(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
