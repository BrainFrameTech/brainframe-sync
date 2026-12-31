// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import 'package:brainframe_sync/src/connection/connection.dart';
import 'package:brainframe_sync/src/records/file_seal.dart';
import 'package:brainframe_sync/src/records/record_keys.dart';
import 'package:test/test.dart';

String hex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

final isSealError = throwsA(isA<FileSealError>());

void main() {
  final key = EngramKey(
    KeyId(List.filled(KeyId.length, 1)),
    List.generate(32, (i) => i),
  );
  final otherKey = EngramKey(
    KeyId(List.filled(KeyId.length, 2)),
    List.generate(32, (i) => i + 1),
  );
  final sha = List.generate(32, (i) => 255 - i);
  final salt = List.generate(fileSaltLength, (i) => 0xa0 + i);
  late FileName name;

  setUpAll(() async => name = await fileName(key, sha));

  /// A file of [size] bytes, each its offset's low byte.
  List<int> plainOf(int size, int number) {
    final start = number * filePiece;
    return [
      for (var i = 0; i < pieceLength(size, number); i++) (start + i) & 0xff,
    ];
  }

  group('test vectors', () {
    // Worked out apart from this package, with Python's hashlib, hmac and
    // the cryptography package's ChaCha20Poly1305.
    test('a file name', () {
      expect(
        hex(name.bytes),
        '161df969caa01fd55cc8902aba42b5ace8a5f42963b304313169862dcd9aef2b',
      );
    });

    test('a one-piece file sealed', () async {
      final sealer = await FileSealer.start(key, name, 5, salt: salt);
      expect(
        hex(await sealer.sealNext([1, 2, 3, 4, 5])),
        'bd44068c66926c9a48eab8dfa8f9941947071a70b7',
      );
    });

    test('a two-piece file sealed', () async {
      // Pins where the number goes in the nonce, and the flag of a piece
      // that isn't the last.
      const size = filePiece + 5;
      final sealer = await FileSealer.start(key, name, size, salt: salt);
      final first = await sealer.sealNext(plainOf(size, 0));
      expect(
        hex((await Sha256().hash(first)).bytes),
        '09a581416c4e3c5ae581f0f2fa38b5f610ae196078362f3e96c95d52d6c00ef8',
      );
      expect(
        hex(await sealer.sealNext(plainOf(size, 1))),
        '6a8a2b2ba2de057b70082bf4286add4cc055bd55fc',
      );
    });
  });

  group('naming', () {
    test('another key names the same file otherwise', () async {
      expect(await fileName(otherKey, sha), isNot(name));
    });

    test('the name is not the SHA-256 or a plain hash of it', () async {
      expect(name.bytes, isNot(sha));
      expect(await fileName(key, sha), name);
    });

    test('a SHA-256 of the wrong length is refused', () {
      expect(() => fileName(key, List.filled(31, 0)), throwsArgumentError);
    });
  });

  group('cutting into pieces', () {
    test('a piece and its sealing fill one sync message', () {
      expect(2 + filePiece + fileTag, maxSyncMessage);
    });

    test('pieces of a file', () {
      expect(pieceCount(0), 1);
      expect(pieceLength(0, 0), 0);
      expect(pieceCount(1), 1);
      expect(pieceCount(filePiece), 1);
      expect(pieceCount(filePiece + 1), 2);
      expect(pieceLength(filePiece + 1, 0), filePiece);
      expect(pieceLength(filePiece + 1, 1), 1);
      expect(() => pieceLength(filePiece + 1, 2), throwsRangeError);
      expect(() => pieceLength(5, -1), throwsRangeError);
      expect(() => pieceCount(-1), throwsArgumentError);
    });

    test('where a broken transfer picks up', () {
      const size = 2 * filePiece + 10;
      expect(pieceAfter(0, size), 0);
      expect(pieceAfter(filePiece, size), 1);
      expect(pieceAfter(2 * filePiece, size), 2);
      // Holding it all: nothing to send.
      expect(pieceAfter(size, size), 3);
      expect(pieceAfter(filePiece, filePiece), 1);
      // Off a boundary, past the end, or before the start.
      expect(pieceAfter(filePiece - 1, size), isNull);
      expect(pieceAfter(size + 1, size), isNull);
      expect(pieceAfter(-1, size), isNull);
      expect(pieceAfter(-filePiece, size), isNull);
      expect(pieceAfter(0, 0), 0);
    });
  });

  group('sealing and opening', () {
    Future<(FileSealer, FileOpener)> pair(int size) async {
      final sealer = await FileSealer.start(key, name, size);
      return (sealer, await FileOpener.start(key, name, size, sealer.salt));
    }

    test('a file of three pieces opens as it was', () async {
      const size = 2 * filePiece + 7;
      final (sealer, opener) = await pair(size);
      for (var n = 0; n < 3; n++) {
        expect(sealer.next, n);
        final sealed = await sealer.sealNext(plainOf(size, n));
        expect(sealed.length, pieceLength(size, n) + fileTag);
        expect(await opener.open(n, sealed), plainOf(size, n));
      }
    });

    test('an empty file is one empty piece', () async {
      final (sealer, opener) = await pair(0);
      final sealed = await sealer.sealNext(const []);
      expect(sealed.length, fileTag);
      expect(await opener.open(0, sealed), isEmpty);
    });

    test('a new salt each time', () async {
      final a = await FileSealer.start(key, name, 5);
      final b = await FileSealer.start(key, name, 5);
      expect(a.salt, isNot(b.salt));
      expect(
        await a.sealNext(plainOf(5, 0)),
        isNot(await b.sealNext(plainOf(5, 0))),
      );
    });

    test('pieces swapped do not open', () async {
      const size = 3 * filePiece;
      final (sealer, opener) = await pair(size);
      final first = await sealer.sealNext(plainOf(size, 0));
      expect(() => opener.open(1, first), isSealError);
    });

    test('a file cut short is caught at its new last piece', () async {
      // Sealed as two pieces; told it is one of filePiece bytes.
      const size = 2 * filePiece;
      final sealer = await FileSealer.start(key, name, size);
      final opener = await FileOpener.start(key, name, filePiece, sealer.salt);
      final first = await sealer.sealNext(plainOf(size, 0));
      expect(() => opener.open(0, first), isSealError);
    });

    test('a file run on is caught at its old last piece', () async {
      final sealer = await FileSealer.start(key, name, filePiece);
      final opener = await FileOpener.start(
        key,
        name,
        2 * filePiece,
        sealer.salt,
      );
      final last = await sealer.sealNext(plainOf(filePiece, 0));
      expect(() => opener.open(0, last), isSealError);
    });

    test('a piece of another file does not open', () async {
      final other = await fileName(key, List.filled(32, 7));
      final sealer = await FileSealer.start(key, other, 5);
      final opener = await FileOpener.start(key, name, 5, sealer.salt);
      expect(
        () async => opener.open(0, await sealer.sealNext(plainOf(5, 0))),
        isSealError,
      );
    });

    test('another salt or key does not open', () async {
      final sealer = await FileSealer.start(key, name, 5);
      final sealed = await sealer.sealNext(plainOf(5, 0));
      final salted = await FileOpener.start(key, name, 5, salt);
      final keyed = await FileOpener.start(otherKey, name, 5, sealer.salt);
      expect(() => salted.open(0, sealed), isSealError);
      expect(() => keyed.open(0, sealed), isSealError);
    });

    test('a changed byte does not open', () async {
      final (sealer, opener) = await pair(5);
      final original = await sealer.sealNext(plainOf(5, 0));
      for (final at in [0, 4, 5, 20]) {
        final sealed = Uint8List.fromList(original);
        sealed[at] ^= 1;
        expect(() => opener.open(0, sealed), isSealError);
      }
    });

    test('a piece of the wrong length or number is refused unopened', () async {
      final (sealer, opener) = await pair(5);
      final sealed = await sealer.sealNext(plainOf(5, 0));
      expect(() => opener.open(0, Uint8List(sealed.length + 1)), isSealError);
      expect(() => opener.open(0, Uint8List(fileTag - 1)), isSealError);
      // Longer than a tag, shorter than the piece: checked, not sliced.
      final larger = await FileOpener.start(key, name, 100, sealer.salt);
      expect(() => larger.open(0, Uint8List(50)), isSealError);
      expect(() => opener.open(1, sealed), isSealError);
      expect(() => opener.open(-1, sealed), isSealError);
    });

    test('a broken transfer picks up from another sender', () async {
      // Pieces 0 from one sender, then 1 and 2 from another, under its salt.
      const size = 2 * filePiece + 3;
      final (first, firstOpener) = await pair(size);
      expect(
        await firstOpener.open(0, await first.sealNext(plainOf(size, 0))),
        plainOf(size, 0),
      );
      final from = pieceAfter(filePiece, size)!;
      final second = await FileSealer.start(key, name, size, from: from);
      final opener = await FileOpener.start(key, name, size, second.salt);
      expect(second.salt, isNot(first.salt));
      for (var n = from; n < 3; n++) {
        expect(
          await opener.open(n, await second.sealNext(plainOf(size, n))),
          plainOf(size, n),
        );
      }
    });

    test('sealing the wrong amount is refused', () async {
      final sealer = await FileSealer.start(key, name, 5);
      expect(() => sealer.sealNext([1, 2]), throwsArgumentError);
      expect(sealer.next, 0);
    });

    test('each piece is sealed once, even asked at once', () async {
      const size = filePiece + 1;
      final sealer = await FileSealer.start(key, name, size);
      final opener = await FileOpener.start(key, name, size, sealer.salt);
      final [first, second] = await Future.wait([
        sealer.sealNext(plainOf(size, 0)),
        sealer.sealNext(plainOf(size, 1)),
      ]);
      expect(await opener.open(0, first), plainOf(size, 0));
      expect(await opener.open(1, second), plainOf(size, 1));
      expect(sealer.next, 2);
      expect(() => sealer.sealNext(const []), throwsStateError);
      expect(() => FileSealer.start(key, name, 5, from: 1), throwsRangeError);
      expect(() => FileSealer.start(key, name, 5, from: -1), throwsRangeError);
    });

    test('a salt of the wrong length is refused', () {
      expect(
        () => FileSealer.start(key, name, 5, salt: [1]),
        throwsArgumentError,
      );
      expect(() => FileOpener.start(key, name, 5, [1]), isSealError);
      expect(() => FileSealer.start(key, name, -1), throwsArgumentError);
    });
  });

  test('a name of the wrong length is refused, and names compare', () {
    expect(() => FileName([1]), throwsArgumentError);
    final copy = FileName(name.bytes);
    expect(copy, name);
    expect(copy.hashCode, name.hashCode);
    expect(copy.toString(), hex(name.bytes));
    expect(name, isNot(FileName(List.filled(32, 0))));
    expect(name == Object(), isFalse);
    expect(const FileSealError('x').toString(), 'FileSealError: x');
  });
}
