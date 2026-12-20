// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:async';

import 'package:brainframe_sync/src/connection/byte_reader.dart';
import 'package:test/test.dart';

final class SocketishError implements Exception {
  const SocketishError();
}

void main() {
  test('a read gathers bytes across chunks, and keeps the rest', () async {
    final reader = ByteReader(
      Stream.fromIterable([
        [1, 2],
        [3, 4, 5],
        [6],
      ]),
    );
    expect(await reader.read(3), [1, 2, 3]);
    expect(await reader.read(1), [4]);
    expect(await reader.read(2), [5, 6]);
    expect(await reader.read(0), isEmpty);
    expect(await reader.read(1), isNull);
  });

  test('a read that the stream ends before is null', () async {
    final reader = ByteReader(Stream.value(const [1, 2]));
    expect(await reader.read(3), isNull);
  });

  test('a failed stream counts as ended', () async {
    final reader = ByteReader(Stream.error(const SocketishError()));
    expect(await reader.read(1), isNull);
  });

  test(
    'a sender that never stops is read no further than asked',
    () async {
      var pulled = 0;
      Stream<List<int>> endless() async* {
        while (true) {
          pulled++;
          yield List.filled(1024, 7);
        }
      }

      final reader = ByteReader(endless());
      expect(await reader.read(10), hasLength(10));
      expect(await reader.read(2000), hasLength(2000));
      expect(pulled, lessThanOrEqualTo(4));
      await reader.cancel();
    },
    timeout: const Timeout(Duration(seconds: 10)),
  );

  test('only one read waits at a time', () async {
    final source = StreamController<List<int>>();
    final reader = ByteReader(source.stream);
    final first = reader.read(1);
    expect(() => reader.read(1), throwsStateError);
    source.add(const [9]);
    expect(await first, [9]);
    await reader.cancel();
    expect(source.hasListener, isFalse);
  });
}
