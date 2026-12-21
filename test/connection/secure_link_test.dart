// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:async';
import 'dart:typed_data';

import 'package:brainframe_sync/src/connection/byte_reader.dart';
import 'package:brainframe_sync/src/connection/connection_key.dart';
import 'package:brainframe_sync/src/connection/noise.dart';
import 'package:brainframe_sync/src/connection/secure_link.dart';
import 'package:test/test.dart';

import 'fake_line.dart';

void main() {
  late NoiseSession ours;
  late NoiseSession theirs;

  setUp(() async {
    final a = await ConnectionKeyPair.generate();
    final b = await ConnectionKeyPair.generate();
    final call = await IkInitiator.start(
      local: a,
      remote: b.publicKey,
      prologue: const [],
    );
    final read = await IkResponder.read(
      local: b,
      prologue: const [],
      message: call.message,
    );
    final answer = await read.answer();
    ours = (await call.finish(answer.message)).session;
    theirs = answer.session;
  });

  /// Our link over [line], and the other end reading what we send.
  SecureLink link(FakeLine line) =>
      SecureLink(line: line, input: ByteReader(line.input), session: ours);

  Future<Uint8List> sealed(List<int> message) => theirs.encrypt(message);

  List<int> framed(Uint8List sealed) => [
    sealed.length >> 8,
    sealed.length & 0xff,
    ...sealed,
  ];

  test('messages go out framed and in order, and come back', () async {
    final line = FakeLine('10.0.0.1');
    final ours = link(line);
    await Future.wait([
      ours.send([1]),
      ours.send([2, 2]),
      ours.send([]),
    ]);
    for (final expected in [
      [1],
      [2, 2],
      <int>[],
    ]) {
      final header = (await line.replies.read(2))!;
      final length = header[0] << 8 | header[1];
      expect(length, expected.length + noiseTagLength);
      expect(
        await theirs.decrypt((await line.replies.read(length))!),
        expected,
      );
    }

    line.send(framed(await sealed([7, 8])));
    expect(await ours.receive(), [7, 8]);
  });

  test('the largest message fits the 2-byte length', () async {
    final line = FakeLine('10.0.0.1');
    final ours = link(line);
    await ours.send(Uint8List(noiseMaxPlaintext));
    expect(line.added.first, [0xff, 0xff]);
    expect(
      () => ours.send(Uint8List(noiseMaxPlaintext + 1)),
      throwsArgumentError,
    );
  });

  group('anything unreadable ends the link', () {
    test('a length too short for a tag', () async {
      final line = FakeLine('10.0.0.1');
      final ours = link(line);
      line.send([0, noiseTagLength - 1, ...List.filled(15, 0)]);
      expect(await ours.receive(), isNull);
      expect(ours.isClosed, isTrue);
      expect(line.destroyed, isTrue);
    });

    test('an altered message', () async {
      final line = FakeLine('10.0.0.1');
      final ours = link(line);
      final message = framed(await sealed([1, 2, 3]));
      message[4] ^= 1;
      line.send(message);
      expect(await ours.receive(), isNull);
      expect(ours.isClosed, isTrue);
    });

    test('the line ending, even mid-message', () async {
      final line = FakeLine('10.0.0.1');
      final ours = link(line);
      line
        ..send([0, 40, 1, 2])
        ..hangUp();
      expect(await ours.receive(), isNull);
      expect(await ours.receive(), isNull);
      await expectLater(ours.send([1]), throwsStateError);
      await ours.done;
    });
  });

  test(
    'a peer that stops reading holds up the sender, not memory',
    () async {
      final line = FakeLine('10.0.0.1', flushes: false);
      final ours = link(line);
      final sends = [for (var i = 0; i < 100; i++) ours.send(Uint8List(1000))];
      await Future<void>.delayed(const Duration(milliseconds: 50));
      // Only the first message has gone out; the rest wait their turn.
      expect(line.added, hasLength(2));
      ours.close();
      // Closing frees every waiting send, the one stuck in flush included.
      for (final send in sends) {
        await expectLater(send, throwsStateError);
      }
    },
    timeout: const Timeout(Duration(seconds: 10)),
  );
}
