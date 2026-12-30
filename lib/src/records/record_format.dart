// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

// The edit record's header, format 0 (records-and-files.md, decision 2).
//
// Every field has one place and one encoding, so a header has exactly one
// valid form: two peers that accept the same record agree on every byte of
// it. Lengths are checked before anything is allocated, and nothing in the
// header is trusted until its signature is checked.
//
//   field             bytes  what it holds, or the values it may take
//   ----------------  -----  ---------------------------------------------
//   version               1  0; 255 is reserved, see [extendedVersion]
//   type                  1  1, an edit record
//   engram length         1  how many bytes the engram takes, 1 to 64
//   engram                n  that many
//   document             16  the note's ULID
//   edit ID              24  crdt_lf's: peer ID, then clock
//   dependency count      1  0 to 128
//   each dependency      56  edit ID, then the SHA-256 of that record; in
//                            order of edit ID, byte by byte, none twice
//   key ID               16  which engram key sealed the body
//   nonce                24  XChaCha20-Poly1305's, random
//   body length           4  big-endian, the sealed body with its 16-byte tag
//   body hash            32  SHA-256 of the sealed body
//   signature            64  Ed25519, by the peer in the edit ID, over a
//                            context string and every byte before it
//
// The sealed body follows: a crdt_lf change in schema 2, sealed under the
// engram key with every byte through the nonce as associated data.

import 'dart:convert';
import 'dart:typed_data';

import '../connection/ensemble_id.dart';
import '../crdt_types.dart';
import 'document_id.dart';
import 'record_keys.dart';

/// The header format this package writes and reads.
const recordFormatVersion = 0;

/// A version byte no format may use as its own number: it is kept to mean
/// that a longer version number follows, should 254 versions ever run out.
///
/// The version byte is the one part of a record fixed forever, since a device
/// reads it before anything else and rejects a version it doesn't know. So no
/// format needs room in byte 0 beyond this. Today a record that starts with it
/// is rejected like any other unknown version.
const extendedVersion = 255;

/// The record type of an edit record.
const editRecordType = 1;

/// The most dependencies an edit record may name.
const maxDependencies = 128;

/// The `crdt_lf` change schema a body holds in format 0. A new schema needs
/// a new format version, decided on purpose; a test fails if `crdt_lf`
/// changes it.
const changeSchema = 2;

/// The bytes of a signature.
const signatureLength = 64;

/// The bytes of a nonce.
const nonceLength = 24;

/// The bytes of an AEAD tag.
const tagLength = 16;

/// What a signature covers before the header, so that a signature made for
/// anything else, such as a later kind of record, can't pass for this one.
final signingContext = utf8.encode('brainframe-sync edit record, format 0\x00');

const _fixedBeforeEngram = 3;
const _fixedAfterEngram =
    DocumentId.length + OperationId.byteLength + 1; // document, edit, count
const _dependencyLength = OperationId.byteLength + RecordHash.length;
const _fixedAfterDependencies =
    KeyId.length + nonceLength + 4 + RecordHash.length + signatureLength;

/// A SHA-256: of a record's signed header, or of its sealed body.
final class RecordHash {
  /// Wraps [bytes], exactly [length] of them.
  RecordHash(List<int> bytes) : bytes = Uint8List.fromList(bytes) {
    if (bytes.length != length) {
      throw ArgumentError.value(bytes.length, 'bytes', 'must be $length bytes');
    }
  }

  /// How many bytes a hash has.
  static const length = 32;

  /// The hash's bytes. Not to be changed.
  final Uint8List bytes;

  @override
  bool operator ==(Object other) =>
      other is RecordHash && _compare(other.bytes, bytes) == 0;

  @override
  int get hashCode => Object.hashAll(bytes);

  @override
  String toString() =>
      bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
}

/// An edit a record builds on, and the hash of the record that carries it.
typedef Dependency = ({OperationId edit, RecordHash hash});

/// Why a header can't be read.
enum HeaderProblem {
  /// Not format 0 or not an edit record: nothing in it can be checked.
  unknownFormat,

  /// Anything else wrong with its layout.
  malformed,
}

/// A header that can't be read, and why.
final class HeaderException implements Exception {
  /// A header with [problem], explained by [message].
  const HeaderException(this.problem, this.message);

  /// What is wrong.
  final HeaderProblem problem;

  /// For people.
  final String message;

  @override
  String toString() => 'HeaderException: $message';
}

/// An edit record's header, read but not yet trusted.
final class RecordHeader {
  RecordHeader._({
    required this.engram,
    required this.document,
    required this.edit,
    required this.dependencies,
    required this.keyId,
    required this.nonce,
    required this.bodyLength,
    required this.bodyHash,
    required this.signature,
    required this.signed,
    required this.associated,
  });

  /// The engram it says it belongs to.
  final EnsembleId engram;

  /// The note it edits.
  final DocumentId document;

  /// The edit it carries, whose peer signed it.
  final OperationId edit;

  /// What it builds on, in order of edit ID.
  final List<Dependency> dependencies;

  /// Which engram key sealed the body.
  final KeyId keyId;

  /// The body's nonce.
  final Uint8List nonce;

  /// The sealed body's length, its tag included.
  final int bodyLength;

  /// The sealed body's SHA-256.
  final RecordHash bodyHash;

  /// The signature.
  final Uint8List signature;

  /// Every byte the signature covers, after [signingContext].
  final Uint8List signed;

  /// The body's associated data: every byte through the nonce.
  final Uint8List associated;

  /// The header's length in bytes.
  int get length => signed.length + signatureLength;

  /// The length of the header that starts [prefix], once enough of it is
  /// there to tell, or null until then.
  ///
  /// Throws a [HeaderException] as soon as the prefix shows it can't be a
  /// header, so a receiver reads no further.
  static int? lengthOf(Uint8List prefix) {
    if (prefix.isEmpty) return null;
    _checkKind(prefix);
    if (prefix.length < _fixedBeforeEngram) return null;
    final engramLength = prefix[2];
    _checkEngramLength(engramLength);
    final countAt = _fixedBeforeEngram + engramLength + _fixedAfterEngram - 1;
    if (prefix.length <= countAt) return null;
    final count = prefix[countAt];
    _checkCount(count);
    return countAt + 1 + count * _dependencyLength + _fixedAfterDependencies;
  }

  /// Reads a header that is exactly [bytes].
  ///
  /// Throws a [HeaderException] if it isn't one, in format 0, in its one
  /// valid form.
  factory RecordHeader.parse(Uint8List bytes) {
    final length = lengthOf(bytes);
    if (length == null || length != bytes.length) {
      throw const HeaderException(
        HeaderProblem.malformed,
        'The header is cut short, or has bytes past its end.',
      );
    }
    var at = _fixedBeforeEngram;
    Uint8List take(int n) => Uint8List.sublistView(bytes, at, at += n);

    final engram = EnsembleId(take(bytes[2]));
    final document = DocumentId(take(DocumentId.length));
    final edit = OperationId.fromUint8List(take(OperationId.byteLength));
    final count = take(1)[0];
    final dependencies = <Dependency>[];
    Uint8List? last;
    for (var i = 0; i < count; i++) {
      final id = take(OperationId.byteLength);
      if (last != null && _compare(last, id) >= 0) {
        throw const HeaderException(
          HeaderProblem.malformed,
          'Dependencies are out of order, or one is named twice.',
        );
      }
      last = id;
      dependencies.add((
        edit: OperationId.fromUint8List(id),
        hash: RecordHash(take(RecordHash.length)),
      ));
    }
    if (dependencies.any((d) => d.edit == edit)) {
      throw const HeaderException(
        HeaderProblem.malformed,
        'An edit can\'t depend on itself.',
      );
    }
    final keyId = KeyId(take(KeyId.length));
    final nonce = take(nonceLength);
    final associatedEnd = at;
    final bodyLength = ByteData.sublistView(take(4)).getUint32(0);
    if (bodyLength < tagLength) {
      throw const HeaderException(
        HeaderProblem.malformed,
        'The body is too short to be sealed.',
      );
    }
    final bodyHash = RecordHash(take(RecordHash.length));
    final signedEnd = at;
    final signature = take(signatureLength);
    return RecordHeader._(
      engram: engram,
      document: document,
      edit: edit,
      dependencies: List.unmodifiable(dependencies),
      keyId: keyId,
      nonce: nonce,
      bodyLength: bodyLength,
      bodyHash: bodyHash,
      signature: signature,
      signed: Uint8List.sublistView(bytes, 0, signedEnd),
      associated: Uint8List.sublistView(bytes, 0, associatedEnd),
    );
  }

  /// The bytes of a header through the nonce, which are also the body's
  /// associated data. The [dependencies] are put in order here.
  static Uint8List encodeStart({
    required EnsembleId engram,
    required DocumentId document,
    required OperationId edit,
    required List<Dependency> dependencies,
    required KeyId keyId,
    required List<int> nonce,
  }) {
    if (dependencies.length > maxDependencies) {
      throw ArgumentError.value(
        dependencies.length,
        'dependencies',
        'at most $maxDependencies',
      );
    }
    if (nonce.length != nonceLength) {
      throw ArgumentError.value(nonce.length, 'nonce', 'must be 24 bytes');
    }
    final ordered = [
      for (final d in dependencies) (id: d.edit.toUint8List(), hash: d.hash),
    ]..sort((a, b) => _compare(a.id, b.id));
    final out = BytesBuilder(copy: false)
      ..addByte(recordFormatVersion)
      ..addByte(editRecordType)
      ..addByte(engram.bytes.length)
      ..add(engram.bytes)
      ..add(document.bytes)
      ..add(edit.toUint8List())
      ..addByte(ordered.length);
    for (final d in ordered) {
      out
        ..add(d.id)
        ..add(d.hash.bytes);
    }
    out
      ..add(keyId.bytes)
      ..add(nonce);
    return out.toBytes();
  }

  /// The bytes the signature covers: [start], then the body's [length] and
  /// [hash].
  static Uint8List encodeSigned(Uint8List start, int length, RecordHash hash) {
    final size = ByteData(4)..setUint32(0, length);
    return (BytesBuilder(copy: false)
          ..add(start)
          ..add(size.buffer.asUint8List())
          ..add(hash.bytes))
        .toBytes();
  }

  static void _checkKind(Uint8List prefix) {
    if (prefix[0] != recordFormatVersion ||
        (prefix.length > 1 && prefix[1] != editRecordType)) {
      throw const HeaderException(
        HeaderProblem.unknownFormat,
        'Not an edit record in format 0.',
      );
    }
  }

  static void _checkEngramLength(int length) {
    if (length < EnsembleId.minLength || length > EnsembleId.maxLength) {
      throw const HeaderException(
        HeaderProblem.malformed,
        'The engram\'s length is out of range.',
      );
    }
  }

  static void _checkCount(int count) {
    if (count > maxDependencies) {
      throw const HeaderException(
        HeaderProblem.malformed,
        'More than $maxDependencies dependencies.',
      );
    }
  }
}

/// Compares two byte strings as unsigned bytes, first byte first.
int _compare(List<int> a, List<int> b) {
  final n = a.length < b.length ? a.length : b.length;
  for (var i = 0; i < n; i++) {
    if (a[i] != b[i]) return a[i] - b[i];
  }
  return a.length - b.length;
}
