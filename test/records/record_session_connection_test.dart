// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'package:brainframe_sync/src/connection/connection.dart';
import 'package:brainframe_sync/src/connection/connection_key.dart';
import 'package:brainframe_sync/src/connection/connection_policy.dart';
import 'package:brainframe_sync/src/records/record_budget.dart';
import 'package:brainframe_sync/src/records/record_check.dart';
import 'package:brainframe_sync/src/records/record_format.dart';
import 'package:brainframe_sync/src/records/record_keys.dart';
import 'package:brainframe_sync/src/records/record_seal.dart';
import 'package:brainframe_sync/src/records/record_session.dart';
import 'package:brainframe_sync/src/records/record_transport.dart';
import 'package:test/test.dart';

import '../connection/devices.dart';
import 'fixtures.dart';
import 'record_session_test.dart' show FakeStore;

void main() {
  late (Device, Device) devices;
  late SigningKeyPair writer;
  late EngramKey key;

  setUp(() async {
    writer = await SigningKeyPair.fromSeed(List.generate(32, (i) => i));
    key = EngramKey(KeyId(List.filled(16, 7)), List.generate(32, (i) => i));
    final [low, high] = [
      await ConnectionKeyPair.generate(),
      await ConnectionKeyPair.generate(),
    ]..sort((x, y) => x.publicKey.compareTo(y.publicKey));
    final a = Device('10.0.0.1', {engram: low});
    final b = Device('10.0.0.2', {engram: high});
    a.welcome(b);
    b.welcome(a);
    final network = {(a.address, a.port): a, (b.address, b.port): b};
    a.start(network);
    b.start(network);
    devices = (a, b);
  });

  tearDown(() {
    devices.$1.manager.close();
    devices.$2.manager.close();
  });

  Future<(Connection, Connection)> connect() async {
    final (a, b) = devices;
    await a.call(b);
    while (a.connections.where((c) => c.isReady).isEmpty ||
        b.connections.where((c) => c.isReady).isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    return (
      a.connections.firstWhere((c) => c.isReady),
      b.connections.firstWhere((c) => c.isReady),
    );
  }

  RecordSession over(
    Connection connection,
    FakePolicy policy,
    FakeStore store,
  ) => RecordSession.over(
    connection,
    engramLimits: limits,
    checker: RecordChecker(policy: policy, onAppError: (_, _) {}),
    store: store,
    budget: RecordBudget(),
    onAppError: (_, _) {},
  );

  FakePolicy policyFor() => FakePolicy()
    ..signers[writerId] = (
      key: writer.publicKey,
      standing: WriterStanding.writer,
    )
    ..keys[key.id] = key;

  test(
    'a record crosses a real connection',
    () async {
      final (ca, cb) = await connect();
      final pa = policyFor();
      final pb = policyFor();
      final sa = FakeStore(pa);
      final sb = FakeStore(pb);
      final a = over(ca, pa, sa);
      over(cb, pb, sb);
      final change = changeOf(editAt(1), {}, 90000);
      final sealed = await sealEditRecord(
        engram: engram,
        document: document,
        change: change,
        dependencies: const {},
        key: key,
        signer: writer,
        limits: limits,
      );
      sa.records[(document, change.id)] = sealed.bytes;
      // Two pieces, through the Noise link and its pings.
      expect(sealed.bytes.length, greaterThan(maxPieceData));
      final answers = await a.offer(document, [
        (edit: change.id, hash: sealed.hash, length: sealed.bytes.length),
      ]);
      expect(answers, [
        const Stored(Verdict.accepted, VerdictReason.checksOut),
      ]);
      expect(sb.records[(document, change.id)], sealed.bytes);
    },
    timeout: const Timeout(Duration(seconds: 20)),
  );

  test(
    'a member who becomes invited is sent no more',
    () async {
      final (ca, _) = await connect();
      final pa = policyFor();
      final a = over(ca, pa, FakeStore(pa));
      ca.standing = Standing.invited;
      await expectLater(
        a.offer(document, [
          (edit: editAt(1), hash: RecordHash(List.filled(32, 0)), length: 10),
        ]),
        throwsStateError,
      );
    },
    timeout: const Timeout(Duration(seconds: 20)),
  );

  test(
    'a connection to an invited peer carries no records',
    () async {
      final (a, b) = devices;
      b.policy.standings.updateAll((_, _) => Standing.invited);
      final (_, cb) = await connect();
      expect(cb.standing, Standing.invited);
      expect(
        () => over(cb, policyFor(), FakeStore(policyFor())),
        throwsArgumentError,
      );
    },
    timeout: const Timeout(Duration(seconds: 20)),
  );
}
