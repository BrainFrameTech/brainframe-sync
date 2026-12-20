// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:math';
import 'dart:typed_data';

import 'package:brainframe_sync/src/connection/connection_key.dart';
import 'package:brainframe_sync/src/connection/ensemble_id.dart';
import 'package:brainframe_sync/src/connection/knock.dart';
import 'package:brainframe_sync/src/connection/noise.dart';
import 'package:test/test.dart';

void main() {
  final ensemble = EnsembleId(const [1, 2, 3]);

  Future<List<ConnectionKeyPair>> keys(int count) => Future.wait([
    for (var i = 0; i < count; i++) ConnectionKeyPair.generate(),
  ]);

  test('the sizes are the ones the design fixes', () {
    expect(knockSlotLength, 96);
    expect(knockLength, 768);
    expect(answerLength, 48);
    expect(confirmLength, 16);
  });

  test('the prologue holds a label, the version and the ID', () {
    final prologue = prologueFor(ensemble);
    expect(prologue.sublist(prologue.length - 5), [
      connectionVersion,
      3,
      1,
      2,
      3,
    ]);
    expect(prologueFor(EnsembleId(const [1, 2])), isNot(prologue));
  });

  test('a knock is always 8 slots that all start like a public key', () async {
    final [us, them] = await keys(2);
    for (var round = 0; round < 20; round++) {
      final knock = await Knock.start(
        local: us,
        ensemble: ensemble,
        members: [them.publicKey],
      );
      expect(knock.message, hasLength(knockLength));
      final slots = {
        for (var at = 0; at < knockLength; at += knockSlotLength)
          knock.message.sublist(at, at + knockSlotLength).toString(),
      };
      expect(slots, hasLength(knockSlots));
      for (var at = 0; at < knockLength; at += knockSlotLength) {
        // Random filler would have this bit set half the time.
        expect(knock.message[at + 31] & 0x80, 0);
      }
    }
  });

  test('the real slot lands anywhere', () async {
    final [us, them] = await keys(2);
    final places = <int>{};
    // It stops once every place is seen; missing one in 400 rounds would take
    // odds of about 1 in 10^22.
    for (var round = 0; round < 400 && places.length < knockSlots; round++) {
      final knock = await Knock.start(
        local: us,
        ensemble: ensemble,
        members: [them.publicKey],
      );
      for (var slot = 0; slot < knockSlots; slot++) {
        final at = slot * knockSlotLength;
        try {
          await IkResponder.read(
            local: them,
            prologue: prologueFor(ensemble),
            message: knock.message.sublist(at, at + knockSlotLength),
          );
          places.add(slot);
        } on NoiseException {
          continue;
        }
      }
    }
    expect(places, hasLength(knockSlots));
  });

  test(
    'a knock leaves out its own key and repeats, and needs 1 to 8 others',
    () async {
      final pairs = await keys(10);
      final us = pairs.first;
      final others = [for (final pair in pairs.skip(1)) pair.publicKey];
      Future<Knock> knock(Iterable<ConnectionKey> members) =>
          Knock.start(local: us, ensemble: ensemble, members: members);

      await expectLater(knock([us.publicKey]), throwsArgumentError);
      await expectLater(knock(const []), throwsArgumentError);
      await expectLater(knock(others), throwsArgumentError);
      await knock([...others.take(8), us.publicKey, others.first]);
    },
  );

  test('each member that answers is found, whichever it is', () async {
    final pairs = await keys(9);
    final us = pairs.first;
    final members = pairs.skip(1).toList();
    for (final member in members) {
      final knock = await Knock.start(
        local: us,
        ensemble: ensemble,
        members: [for (final m in members) m.publicKey],
      );
      final match = await readKnock(knock.message, [
        (ensemble: ensemble, key: member),
      ]);
      expect(match!.call.caller, us.publicKey);
      final (:session, :message) = await match.call.answer();
      final found = await knock.finish(message);
      expect(found.remote, member.publicKey);
      expect(found.session.handshakeHash, session.handshakeHash);
      expect(() => knock.finish(message), throwsStateError);
    }
  });

  test('an answer that no member sent is refused', () async {
    final [us, them] = await keys(2);
    final knock = await Knock.start(
      local: us,
      ensemble: ensemble,
      members: [them.publicKey],
    );
    final noise = Uint8List.fromList(
      List.generate(answerLength, (_) => Random().nextInt(256)),
    );
    await expectLater(knock.finish(noise), throwsA(isA<NoiseException>()));
  });

  test('a knock is read only by the engram it is for', () async {
    final [us, them, other] = await keys(3);
    final elsewhere = EnsembleId(const [9]);
    final knock = await Knock.start(
      local: us,
      ensemble: ensemble,
      members: [them.publicKey],
    );
    final match = await readKnock(knock.message, [
      (ensemble: elsewhere, key: them),
      (ensemble: ensemble, key: other),
      (ensemble: ensemble, key: them),
    ]);
    expect(match!.ensemble, ensemble);
    expect(match.local, same(them));
    expect(
      await readKnock(knock.message, [(ensemble: elsewhere, key: them)]),
      isNull,
    );
    expect(
      await readKnock(knock.message, [(ensemble: ensemble, key: other)]),
      isNull,
    );
  });

  test('a knock must be exactly its length', () async {
    final [us] = await keys(1);
    final engrams = [(ensemble: ensemble, key: us)];
    expect(
      () => readKnock(Uint8List(knockLength - 1), engrams),
      throwsArgumentError,
    );
    expect(await readKnock(Uint8List(knockLength), engrams), isNull);
  });
}
