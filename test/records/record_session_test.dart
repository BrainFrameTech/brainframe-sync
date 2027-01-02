// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:async';
import 'dart:collection';
import 'dart:math';
import 'dart:typed_data';

import 'package:brainframe_sync/src/connection/connection.dart'
    show maxSyncMessage;
import 'package:brainframe_sync/src/connection/connection_key.dart';
import 'package:brainframe_sync/src/connection/ensemble_id.dart';
import 'package:brainframe_sync/src/connection/limits.dart';
import 'package:brainframe_sync/src/crdt_types.dart';
import 'package:brainframe_sync/src/records/document_id.dart';
import 'package:brainframe_sync/src/records/engram_limits.dart';
import 'package:brainframe_sync/src/records/record_budget.dart';
import 'package:brainframe_sync/src/records/record_check.dart';
import 'package:brainframe_sync/src/records/record_format.dart';
import 'package:brainframe_sync/src/records/record_keys.dart';
import 'package:brainframe_sync/src/records/record_seal.dart';
import 'package:brainframe_sync/src/records/record_session.dart';
import 'package:brainframe_sync/src/records/record_transport.dart';
import 'package:fake_async/fake_async.dart';
import 'package:test/test.dart';

import 'channels.dart';
import 'fixtures.dart';

/// The app's records on one device.
final class FakeStore implements RecordStore {
  FakeStore(this.policy);

  final FakePolicy policy;
  final records = <(DocumentId, OperationId), Uint8List>{};
  final saved = <RecordCheck>[];
  var saveCalls = 0;
  Completer<void>? holdSaves;
  Object? failSaves;
  int chunk = 1 << 20;
  var pulled = 0;
  void Function()? onSave;
  Object? failOpen;
  var hangOpen = false;
  Duration? chunkDelay;

  @override
  Stream<List<int>> openRecord(
    EnsembleId engram,
    DocumentId document,
    OperationId edit,
  ) {
    if (failOpen case final error?) throw error;
    if (hangOpen) return StreamController<List<int>>().stream;
    return _read(document, edit);
  }

  Stream<List<int>> _read(DocumentId document, OperationId edit) async* {
    final bytes = records[(document, edit)]!;
    for (var at = 0; at < bytes.length; at += chunk) {
      final end = min(at + chunk, bytes.length);
      if (chunkDelay case final delay?) await Future<void>.delayed(delay);
      pulled += end - at;
      yield Uint8List.sublistView(bytes, at, end);
    }
  }

  @override
  Future<void> save(
    EnsembleId engram,
    RecordCheck check,
    Uint8List record,
  ) async {
    saveCalls++;
    onSave?.call();
    if (failSaves case final error?) throw error;
    await holdSaves?.future;
    saved.add(check);
    policy.records[check.header!.edit] = check.hash!;
    records[(check.header!.document, check.header!.edit)] = record;
  }
}

late SigningKeyPair writer;
late EngramKey key;

/// One device's side of a connection.
final class Device {
  Device({
    required this.channel,
    EngramLimits? sizes,
    RecordBudget? budget,
    Object? peer,
    this.limits = const RecordLimits(),
    ConnectionLimits connectionLimits = const ConnectionLimits(),
    bool Function()? mayExchange,
  }) : sizes = sizes ?? limits0,
       budget = budget ?? RecordBudget() {
    policy
      ..signers[writerId] = (
        key: writer.publicKey,
        standing: WriterStanding.writer,
      )
      ..keys[key.id] = key;
    store = FakeStore(policy);
    session = RecordSession(
      channel: channel,
      engram: engram,
      peer: peer ?? Object(),
      engramLimits: this.sizes,
      checker: RecordChecker(
        policy: policy,
        onAppError: (error, _) => errors.add(error),
        limits: connectionLimits,
      ),
      store: store,
      budget: this.budget,
      onAppError: (error, _) => errors.add(error),
      limits: limits,
      mayExchange: mayExchange,
      onOtherVersion: others.add,
    );
  }

  /// The other versions of edits it was offered.
  final others = <OtherVersion>[];

  static final limits0 = EngramLimits(noteLimit: 4096, fileCap: 1 << 20);

  final MemoryChannel channel;
  final EngramLimits sizes;
  final RecordBudget budget;
  final RecordLimits limits;
  final policy = FakePolicy();
  late final FakeStore store;
  late final RecordSession session;
  final errors = <Object>[];

  /// Seals an edit at [l] and keeps it, as the app would.
  Future<OfferEntry> write(
    int l, {
    int payload = 8,
    SigningKeyPair? signer,
    Set<OperationId> deps = const {},
    Map<OperationId, RecordHash> hashes = const {},
  }) async {
    final change = changeOf(editAt(l), deps, payload);
    final sealed = await sealEditRecord(
      engram: engram,
      document: document,
      change: change,
      dependencies: hashes,
      key: key,
      signer: signer ?? writer,
      limits: sizes,
    );
    store.records[(document, change.id)] = sealed.bytes;
    policy.records[change.id] = sealed.hash;
    return (edit: change.id, hash: sealed.hash, length: sealed.bytes.length);
  }
}

(Device, Device) pair({
  EngramLimits? aSizes,
  EngramLimits? bSizes,
  RecordLimits limits = const RecordLimits(),
}) {
  final (ca, cb) = MemoryChannel.pair();
  return (
    Device(channel: ca, sizes: aSizes, limits: limits),
    Device(channel: cb, sizes: bSizes, limits: limits),
  );
}

/// A session at one end, and a test speaking the protocol by hand at the
/// other.
final class ByHand {
  ByHand({RecordLimits limits = const RecordLimits(), EngramLimits? sizes})
    : sizes = sizes ?? Device.limits0 {
    final (ours, theirs) = MemoryChannel.pair();
    raw = ours;
    device = Device(channel: theirs, limits: limits, sizes: this.sizes);
  }

  final EngramLimits sizes;
  late final MemoryChannel raw;
  late final Device device;

  Future<void> hello() => raw.send(helloFor(sizes));

  Future<Uint8List> next() async => (await raw.receive())!;

  /// The next message of [type], skipping others.
  Future<Uint8List> nextOf(int type) async {
    while (true) {
      final message = await next();
      if (message[0] == type) return message;
    }
  }
}

Uint8List helloFor(EngramLimits sizes, {int version = 0}) {
  final hello = ByteData(14)
    ..setUint8(0, TransportType.hello)
    ..setUint8(1, version)
    ..setUint32(2, sizes.noteLimit);
  setUint64(hello, 6, sizes.fileCap);
  return hello.buffer.asUint8List();
}

Uint8List offerMessage(List<OfferEntry> entries, {int? count}) {
  final out = BytesBuilder()
    ..addByte(TransportType.offer)
    ..add(document.bytes)
    ..addByte(count ?? entries.length);
  for (final entry in entries) {
    out
      ..add(entry.edit.toUint8List())
      ..add(entry.hash.bytes)
      ..add((ByteData(4)..setUint32(0, entry.length)).buffer.asUint8List());
  }
  return out.toBytes();
}

OfferEntry fakeEntry(int l, int length) =>
    (edit: editAt(l), hash: RecordHash(List.filled(32, l)), length: length);

const short = Timeout(Duration(seconds: 10));

void main() {
  setUpAll(() async {
    writer = await SigningKeyPair.fromSeed(List.generate(32, (i) => i));
    key = EngramKey(KeyId(List.filled(16, 7)), List.generate(32, (i) => i));
  });

  group('the wire', () {
    test('codes are pinned', () {
      expect(storedVerdicts, [
        Verdict.accepted,
        Verdict.quarantined,
        Verdict.pending,
        Verdict.duplicate,
        Verdict.conflicting,
      ]);
      expect(sentRefusals, [
        Refusal.rejected,
        Refusal.notAsOffered,
        Refusal.notSaved,
        Refusal.unanswered,
        Refusal.stalled,
      ]);
      expect(encodeAnswer(const Refused(Refusal.stalled)), (9, 0));
      // Every reason has a code, once; a new one goes at the end.
      expect(reasonCodes.toSet(), VerdictReason.values.toSet());
      expect(reasonCodes, hasLength(VerdictReason.values.length));
      expect(reasonCodes.first, VerdictReason.checksOut);
      expect(reasonCodes.last, VerdictReason.dependenciesMissing);
      expect(encodeAnswer(const Refused(Refusal.notSaved)), (7, 0));
      expect(
        encodeAnswer(const Refused(Refusal.rejected, VerdictReason.malformed)),
        (5, 2),
      );
      expect(
        encodeAnswer(
          const Stored(Verdict.pending, VerdictReason.dependenciesMissing),
        ),
        (2, 18),
      );
    });

    test('every answer sent reads back, and nothing else does', () {
      for (final verdict in storedVerdicts) {
        for (final reason in VerdictReason.values) {
          final answer = Stored(verdict, reason);
          final (o, r) = encodeAnswer(answer);
          expect(decodeAnswer(o, r), answer);
        }
      }
      for (final reason in VerdictReason.values) {
        final answer = Refused(Refusal.rejected, reason);
        final (o, r) = encodeAnswer(answer);
        expect(decodeAnswer(o, r), answer);
      }
      for (final refusal in [
        Refusal.notAsOffered,
        Refusal.notSaved,
        Refusal.unanswered,
        Refusal.stalled,
      ]) {
        final (o, r) = encodeAnswer(Refused(refusal));
        expect(decodeAnswer(o, r), Refused(refusal));
        expect(decodeAnswer(o, 1), isNull);
      }
      expect(decodeAnswer(10, 0), isNull);
      expect(decodeAnswer(0, reasonCodes.length), isNull);
      expect(() => encodeAnswer(const NotWanted()), throwsArgumentError);
    });

    test('a 64-bit number is written high half first', () {
      final bytes = ByteData(8);
      setUint64(bytes, 0, 0x0102030405060708);
      expect(bytes.buffer.asUint8List(), [1, 2, 3, 4, 5, 6, 7, 8]);
      for (final value in [
        0,
        1,
        0xffffffff,
        0x100000000,
        1 << 40,
        (1 << 53) - 1,
      ]) {
        setUint64(bytes, 0, value);
        expect(getUint64(bytes, 0), value);
      }
    });

    test('a piece fits a message', () {
      expect(maxPieceData + 2, maxSyncMessage);
      expect(maxSyncMessage, 65518);
      expect(
        offerMessage([for (var i = 0; i < 64; i++) fakeEntry(i, 1)]).length,
        lessThan(4096),
      );
    });
  });

  group('the budget', () {
    test('holds no more than its total, or a peer\'s share', () {
      final budget = RecordBudget(total: 100, perPeer: 60);
      expect(budget.reserve('a', 60), isTrue);
      expect(budget.reserve('a', 1), isFalse);
      expect(budget.reserve('b', 41), isFalse);
      expect(budget.reserve('b', 40), isTrue);
      expect(budget.used, 100);
      expect(budget.heldBy('a'), 60);
      budget.release('a', 60);
      expect(budget.heldBy('a'), 0);
      expect(budget.highWater, 100);
      expect(() => budget.reserve('a', 61), throwsArgumentError);
      expect(() => budget.release('a', 1), throwsStateError);
      expect(budget.fits(60), isTrue);
      expect(budget.fits(61), isFalse);
      expect(() => RecordBudget(total: 10, perPeer: 11), throwsArgumentError);
    });

    test('tells those waiting when room is freed, once', () {
      final budget = RecordBudget(total: 10, perPeer: 10);
      var called = 0;
      void retry() => called++;
      budget
        ..reserve('a', 10)
        ..whenFreed(retry)
        ..whenFreed(retry)
        ..release('a', 5);
      expect(called, 1);
      budget.release('a', 5);
      expect(called, 1);
      budget
        ..whenFreed(retry)
        ..stopWaiting(retry)
        ..reserve('a', 1)
        ..release('a', 1);
      expect(called, 1);
    });

    test('a peer\'s connections share one part, by its key', () async {
      final key = (await ConnectionKeyPair.generate()).publicKey;
      final again = ConnectionKey(key.bytes);
      expect(identical(key, again), isFalse);
      final budget = RecordBudget(total: 100, perPeer: 60);
      expect(budget.reserve(key, 60), isTrue);
      expect(budget.reserve(again, 1), isFalse);
      expect(budget.heldBy(again), 60);
    });

    test('a record is claimed by one connection at a time', () {
      final budget = RecordBudget();
      expect(budget.claim(('e', 1)), isTrue);
      expect(budget.claim(('e', 1)), isFalse);
      expect(budget.claimed, 1);
      budget.unclaim(('e', 1));
      expect(budget.claim(('e', 1)), isTrue);
    });

    test('defaults to 16 MiB, one full-size record a peer', () {
      final budget = RecordBudget();
      expect(budget.total, 16 << 20);
      expect(budget.perPeer, EngramLimits.mostRecordCap);
      expect(budget.total ~/ budget.perPeer, 5);
    });
  });

  group('opening', () {
    test('two sides with the same limits exchange records', () async {
      final (a, b) = pair();
      final entry = await a.write(1);
      final answers = await a.session.offer(document, [entry]);
      expect(answers, [
        const Stored(Verdict.accepted, VerdictReason.checksOut),
      ]);
      expect(b.store.saved.single.header!.edit, editAt(1));
    }, timeout: short);

    for (final (what, other) in [
      ('note limit', EngramLimits(noteLimit: 4097, fileCap: 1 << 20)),
      ('file cap', EngramLimits(noteLimit: 4096, fileCap: (1 << 20) + 1)),
      ('large file cap', EngramLimits(noteLimit: 4096, fileCap: 1 << 40)),
    ]) {
      test('another $what closes the connection', () async {
        final (a, b) = pair(bSizes: other);
        expect(await a.session.done, SessionEnd.mismatch);
        expect(
          await b.session.done,
          isIn([SessionEnd.mismatch, SessionEnd.lost]),
        );
        await expectLater(
          a.session.offer(document, [fakeEntry(1, 100)]),
          throwsA(isA<SessionEnded>()),
        );
      }, timeout: short);
    }

    test('another format version closes it', () async {
      final by = ByHand();
      await by.raw.send(helloFor(Device.limits0, version: 1));
      expect(await by.device.session.done, SessionEnd.mismatch);
    }, timeout: short);

    test('hello says the format and both limits', () async {
      final by = ByHand();
      expect(await by.next(), helloFor(Device.limits0));
    }, timeout: short);
  });

  group('offering', () {
    test('only what the receiver lacks is sent', () async {
      final (a, b) = pair();
      final one = await a.write(1);
      final two = await a.write(2);
      final three = await a.write(3);
      b.policy.records[two.edit] = two.hash;
      final answers = await a.session.offer(document, [one, two, three]);
      expect(answers, [
        const Stored(Verdict.accepted, VerdictReason.checksOut),
        const NotWanted(),
        const Stored(Verdict.accepted, VerdictReason.checksOut),
      ]);
      expect(
        [for (final c in b.store.saved) c.header!.edit],
        [editAt(1), editAt(3)],
      );
    }, timeout: short);

    test('records arrive in order, with their verdicts', () async {
      final (a, b) = pair();
      final one = await a.write(1);
      final two = await a.write(
        2,
        deps: {editAt(1)},
        hashes: {editAt(1): one.hash},
      );
      final three = await a.write(
        3,
        deps: {editAt(9)},
        hashes: {editAt(9): RecordHash(List.filled(32, 9))},
      );
      final answers = await a.session.offer(document, [one, two, three]);
      expect(answers, [
        const Stored(Verdict.accepted, VerdictReason.checksOut),
        const Stored(Verdict.accepted, VerdictReason.checksOut),
        const Stored(Verdict.pending, VerdictReason.dependenciesMissing),
      ]);
    }, timeout: short);

    test('a rejected record is refused, and not offered again', () async {
      final (a, b) = pair();
      final forged = await a.write(1, signer: await SigningKeyPair.generate());
      expect(await a.session.offer(document, [forged]), [
        const Refused(Refusal.rejected, VerdictReason.badSignature),
      ]);
      final before = a.channel.bytesSent;
      expect(await a.session.offer(document, [forged]), [
        const Refused(Refusal.refusedBefore),
      ]);
      expect(a.channel.bytesSent, before);
      expect(b.store.saveCalls, 0);
    }, timeout: short);

    test('only so many refusals are remembered', () async {
      final (a, b) = pair(limits: const RecordLimits(refusedRemembered: 2));
      final other = await SigningKeyPair.generate();
      final forged = [
        for (var l = 1; l <= 3; l++) await a.write(l, signer: other),
      ];
      for (final entry in forged) {
        await a.session.offer(document, [entry]);
      }
      // The first is forgotten, so offered and refused again.
      expect(await a.session.offer(document, [forged[0]]), [
        const Refused(Refusal.rejected, VerdictReason.badSignature),
      ]);
      expect(await a.session.offer(document, [forged[2]]), [
        const Refused(Refusal.refusedBefore),
      ]);
    }, timeout: short);

    test('a record that is not the one offered is refused', () async {
      final (a, b) = pair();
      final one = await a.write(1);
      final lie = (
        edit: one.edit,
        hash: RecordHash(List.filled(32, 0)),
        length: one.length,
      );
      expect(await a.session.offer(document, [lie]), [
        const Refused(Refusal.notAsOffered),
      ]);
    }, timeout: short);

    test('one larger than the engram allows breaks it', () async {
      // Both sides share the limits, so no honest sender offers one.
      for (final length in [Device.limits0.recordCap + 1, 0]) {
        final by = ByHand();
        await by.hello();
        await by.raw.send(offerMessage([fakeEntry(1, length)]));
        expect(await by.device.session.done, SessionEnd.protocolBroken);
      }
    }, timeout: short);

    test('one larger than this device could hold is not wanted', () async {
      final (raw, theirs) = MemoryChannel.pair();
      Device(channel: theirs, budget: RecordBudget(total: 100, perPeer: 100));
      await raw.send(helloFor(Device.limits0));
      await raw.send(offerMessage([fakeEntry(1, 101), fakeEntry(2, 100)]));
      Uint8List want;
      while ((want = (await raw.receive())!)[0] != TransportType.want) {}
      expect(want[1], 2);
    }, timeout: short);

    test('an edit named twice is wanted once', () async {
      final by = ByHand();
      await by.hello();
      await by.raw.send(offerMessage([fakeEntry(1, 300), fakeEntry(1, 300)]));
      final want = await by.nextOf(TransportType.want);
      expect(want[1], 1);
    }, timeout: short);

    test(
      'an app that cannot say what it holds means nothing is wanted',
      () async {
        final (a, b) = pair();
        final one = await a.write(1);
        b.policy.fail = StateError('disk gone');
        expect(await a.session.offer(document, [one]), [const NotWanted()]);
      },
      timeout: short,
    );

    test('offers are checked before they are sent', () async {
      final (a, _) = pair();
      expect(() => a.session.offer(document, []), throwsArgumentError);
      expect(
        () => a.session.offer(document, [
          for (var i = 0; i < 65; i++) fakeEntry(i, 1),
        ]),
        throwsArgumentError,
      );
      expect(
        () => a.session.offer(document, [fakeEntry(1, 0)]),
        throwsArgumentError,
      );
      expect(
        () => a.session.offer(document, [
          fakeEntry(1, Device.limits0.recordCap + 1),
        ]),
        throwsArgumentError,
      );
      // Each waits its turn, up to a bound.
      final waiting = [
        for (var i = 0; i < maxOffersWaiting; i++)
          a.session.offer(document, [fakeEntry(i + 1, 100)]),
      ];
      for (final offer in waiting) {
        offer.ignore();
      }
      await expectLater(
        a.session.offer(document, [fakeEntry(99, 100)]),
        throwsStateError,
      );
      a.session.close();
      for (final offer in waiting) {
        await expectLater(offer, throwsA(isA<SessionEnded>()));
      }
    }, timeout: short);
  });

  group('acknowledging', () {
    test('nothing is answered before the app saves it', () async {
      final (a, b) = pair();
      final one = await a.write(1);
      b.store.holdSaves = Completer();
      var answered = false;
      final offered = a.session.offer(document, [one]).then((answers) {
        answered = true;
        return answers;
      });
      await pumpEventQueue(times: 200);
      expect(b.store.saveCalls, 1);
      expect(answered, isFalse);
      b.store.holdSaves!.complete();
      expect(await offered, [
        const Stored(Verdict.accepted, VerdictReason.checksOut),
      ]);
    }, timeout: short);

    test(
      'one that became held while arriving is a duplicate, not saved again',
      () async {
        final (a, b) = pair();
        final one = await a.write(1);
        final hold = b.policy.holdSigner = Completer();
        final offered = a.session.offer(document, [one]);
        await pumpEventQueue(times: 200);
        // Another connection brought it meanwhile.
        b.policy.records[one.edit] = one.hash;
        hold.complete();
        expect(await offered, [
          const Stored(Verdict.duplicate, VerdictReason.alreadyHeld),
        ]);
        expect(b.store.saveCalls, 0);
      },
      timeout: short,
    );

    test('a save that takes too long is refused as not saved', () async {
      final (a, b) = pair(
        limits: const RecordLimits(saveTime: Duration(milliseconds: 100)),
      );
      final one = await a.write(1);
      b.store.holdSaves = Completer();
      expect(await a.session.offer(document, [one]), [
        const Refused(Refusal.notSaved),
      ]);
    }, timeout: short);

    test('a save that took too long keeps its bytes in the budget until it '
        'ends', () async {
      final (a, b) = pair(
        limits: const RecordLimits(saveTime: Duration(milliseconds: 100)),
      );
      final one = await a.write(1);
      final hold = b.store.holdSaves = Completer();
      expect(await a.session.offer(document, [one]), [
        const Refused(Refusal.notSaved),
      ]);
      // The app may still hold the record, so a peer can't send another
      // in its place.
      expect(b.budget.used, one.length);
      hold.complete();
      await pumpEventQueue();
      expect(b.budget.used, 0);
    }, timeout: short);

    test('a save that fails is refused, and reported', () async {
      final (a, b) = pair();
      final one = await a.write(1);
      b.store.failSaves = StateError('full');
      expect(await a.session.offer(document, [one]), [
        const Refused(Refusal.notSaved),
      ]);
      expect(b.errors.single, isA<StateError>());
    }, timeout: short);

    test(
      'a record the app answers nothing about is refused as unanswered',
      () async {
        final (ca, cb) = MemoryChannel.pair();
        final a = Device(channel: ca);
        final b = Device(
          channel: cb,
          connectionLimits: const ConnectionLimits(
            handshakeTime: Duration(milliseconds: 100),
          ),
        );
        final one = await a.write(1);
        final hang = b.policy.holdSigner = Completer();
        expect(await a.session.offer(document, [one]), [
          const Refused(Refusal.unanswered),
        ]);
        hang.complete();
      },
      timeout: short,
    );

    test('at most 4 records go unanswered', () async {
      final (a, b) = pair();
      final entries = [for (var l = 1; l <= 10; l++) await a.write(l)];
      b.store.holdSaves = Completer();
      final offered = a.session.offer(document, entries);
      await pumpEventQueue(times: 500);
      // Saved one at a time: the first waits on the app, and three more have
      // arrived behind it, granted but unanswered.
      int grants() =>
          b.channel.sent.where((m) => m[0] == TransportType.grant).length;
      expect(grants(), maxUnanswered);
      expect(b.store.saveCalls, 1);
      b.store.holdSaves!.complete();
      final answers = await offered;
      expect(
        answers,
        everyElement(const Stored(Verdict.accepted, VerdictReason.checksOut)),
      );
      expect(b.store.saveCalls, 10);
    }, timeout: short);

    test('a slow app holds up nothing coming the other way', () async {
      final (a, b) = pair();
      final toB = await a.write(1);
      final toA = await b.write(2);
      a.policy.records.remove(toA.edit);
      b.store.holdSaves = Completer();
      final waiting = a.session.offer(document, [toB]);
      await pumpEventQueue(times: 200);
      expect(await b.session.offer(document, [toA]), [
        const Stored(Verdict.accepted, VerdictReason.checksOut),
      ]);
      b.store.holdSaves!.complete();
      await waiting;
    }, timeout: short);
  });

  group('memory', () {
    test(
      'many senders never take more than the budget',
      () async {
        // Scaled down: a 1 KiB note limit makes records of up to 32 KiB, and
        // the budget is three of those, two for any one peer.
        final sizes = EngramLimits(noteLimit: 1024, fileCap: 0);
        final budget = RecordBudget(
          total: 3 * sizes.recordCap,
          perPeer: 2 * sizes.recordCap,
        );
        final senders = <Device>[];
        final receivers = <Device>[];
        var worstPeer = 0;
        for (var p = 0; p < 6; p++) {
          final (ca, cb) = MemoryChannel.pair();
          senders.add(Device(channel: ca, sizes: sizes));
          final peer = 'peer $p';
          final receiver = Device(
            channel: cb,
            sizes: sizes,
            budget: budget,
            peer: peer,
          );
          receiver.store.onSave = () =>
              worstPeer = max(worstPeer, budget.heldBy(peer));
          receivers.add(receiver);
        }
        final payload = sizes.bodyCap - 200;
        final offers = <Future<List<RecordAnswer>>>[];
        for (var p = 0; p < 6; p++) {
          final entries = [
            for (var r = 0; r < 4; r++)
              await senders[p].write(p * 10 + r + 1, payload: payload),
          ];
          offers.add(senders[p].session.offer(document, entries));
        }
        final all = await Future.wait(offers);
        expect(all.expand((a) => a), everyElement(isA<Stored>()));
        expect(budget.highWater, lessThanOrEqualTo(budget.total));
        expect(budget.highWater, greaterThan(budget.perPeer));
        expect(worstPeer, lessThanOrEqualTo(budget.perPeer));
        expect(budget.used, 0);
      },
      timeout: const Timeout(Duration(minutes: 1)),
    );

    test('what a session held is freed when it ends', () async {
      final budget = RecordBudget();
      final (raw, theirs) = MemoryChannel.pair();
      final device = Device(channel: theirs, budget: budget, peer: 'them');
      await raw.send(helloFor(Device.limits0));
      await raw.send(offerMessage([fakeEntry(1, 5000), fakeEntry(2, 5000)]));
      while ((await raw.receive())![0] != TransportType.grant) {}
      expect(budget.heldBy('them'), 10000);
      await raw.send(Uint8List.fromList([TransportType.piece, 0, 1, 2, 3]));
      await pumpEventQueue();
      device.session.close();
      expect(budget.used, 0);
    }, timeout: short);

    test(
      'a record is sent a piece at a time, as fast as it leaves',
      () async {
        final sizes = EngramLimits(noteLimit: 16 * 1024, fileCap: 0);
        final (ca, cb) = MemoryChannel.pair();
        final a = Device(channel: ca, sizes: sizes);
        final b = Device(channel: cb, sizes: sizes);
        final big = await a.write(1, payload: 300 * 1024);
        a.store.chunk = 4096;
        await pumpEventQueue();
        final gate = ca.gate = Gate();
        final offered = a.session.offer(document, [big]);
        var released = 0;
        while (b.store.saveCalls == 0) {
          gate.release();
          released++;
          await pumpEventQueue(times: 20);
          // Never more read from the app than has left, plus a piece being
          // made and one chunk.
          final leftBytes = ca.sent
              .where((m) => m[0] == TransportType.piece)
              .fold(0, (s, m) => s + m.length - 2);
          expect(
            a.store.pulled,
            lessThanOrEqualTo(leftBytes + maxPieceData + 4096),
          );
          if (released > 1000) fail('never arrived');
        }
        ca.gate = null;
        gate.release(100);
        expect(await offered, [
          const Stored(Verdict.accepted, VerdictReason.checksOut),
        ]);
      },
      timeout: const Timeout(Duration(seconds: 30)),
    );
  });

  group('fixes found in review', () {
    test('a peer that sends without reading is cut off', () async {
      // Offers it can't take need no question to the app, so each is
      // answered at once; with nothing read, the answers would pile up.
      final (raw, theirs) = MemoryChannel.pair();
      final device = Device(
        channel: theirs,
        budget: RecordBudget(total: 100, perPeer: 100),
      );
      theirs.gate = Gate();
      await raw.send(helloFor(Device.limits0));
      for (var i = 0; i < 200 && !device.session.isEnded; i++) {
        await raw.send(offerMessage([fakeEntry(1, 101)]));
        await pumpEventQueue(times: 2);
      }
      expect(await device.session.done, SessionEnd.protocolBroken);
    }, timeout: short);

    test('a record being saved stays counted after its session ends', () async {
      final budget = RecordBudget();
      final (ca, cb) = MemoryChannel.pair();
      final a = Device(channel: ca);
      final b = Device(channel: cb, budget: budget, peer: 'a');
      final one = await a.write(1);
      final hold = b.store.holdSaves = Completer();
      unawaited(a.session.offer(document, [one]).then((_) {}, onError: (_) {}));
      while (b.store.saveCalls == 0) {
        await pumpEventQueue();
      }
      b.session.close();
      expect(budget.used, one.length);
      expect(budget.claimed, 1);
      hold.complete();
      await pumpEventQueue(times: 50);
      expect(budget.used, 0);
      expect(budget.claimed, 0);
    }, timeout: short);

    test(
      'a record on its way from another device is not wanted again',
      () async {
        final budget = RecordBudget();
        final (c1, d1) = MemoryChannel.pair();
        final (c2, d2) = MemoryChannel.pair();
        final x = Device(channel: c1);
        final y = Device(channel: c2);
        final b1 = Device(channel: d1, budget: budget, peer: 'x');
        final b2 = Device(channel: d2, budget: budget, peer: 'y');
        // One app behind both connections.
        b2.policy.records = b1.policy.records;
        final fromX = await x.write(1);
        y.store.records[(document, fromX.edit)] =
            x.store.records[(document, fromX.edit)]!;
        final hold = b1.store.holdSaves = Completer();
        final first = x.session.offer(document, [fromX]);
        while (b1.store.saveCalls == 0) {
          await pumpEventQueue();
        }
        // Waits while x's is on its way, then holds it.
        final second = y.session.offer(document, [fromX]);
        await pumpEventQueue(times: 50);
        expect(b2.store.saveCalls, 0);
        hold.complete();
        expect(await first, [
          const Stored(Verdict.accepted, VerdictReason.checksOut),
        ]);
        expect(await second, [const NotWanted()]);
        expect(b2.store.saveCalls, 0);
        expect(budget.claimed, 0);
      },
      timeout: short,
    );

    test(
      'a made-up offer of an edit keeps no one else from bringing it',
      () async {
        final budget = RecordBudget();
        final (raw, theirs) = MemoryChannel.pair();
        final (c2, d2) = MemoryChannel.pair();
        final hostile = Device(
          channel: theirs,
          budget: budget,
          peer: 'h',
          limits: const RecordLimits(stallTime: Duration(milliseconds: 200)),
        );
        final y = Device(channel: c2);
        final b2 = Device(channel: d2, budget: budget, peer: 'y');
        final real = await y.write(1);
        await raw.send(helloFor(Device.limits0));
        // The same edit under another hash, never sent.
        await raw.send(offerMessage([fakeEntry(1, real.length)]));
        while (budget.claimed == 0) {
          await pumpEventQueue();
        }
        // Waits for the made-up one to stall, rather than turned away.
        expect(await y.session.offer(document, [real]), [
          const Stored(Verdict.accepted, VerdictReason.checksOut),
        ]);
        expect(b2.store.saveCalls, 1);
        hostile.session.close();
      },
      timeout: short,
    );

    test('two versions of one edit, from two devices at once, are checked one '
        'after the other', () async {
      final budget = RecordBudget();
      final (c1, d1) = MemoryChannel.pair();
      final (c2, d2) = MemoryChannel.pair();
      final x = Device(channel: c1);
      final y = Device(channel: c2);
      final b1 = Device(channel: d1, budget: budget, peer: 'x');
      final b2 = Device(channel: d2, budget: budget, peer: 'y');
      // One app behind both connections.
      b2.policy.records = b1.policy.records;
      final v1 = await x.write(1, payload: 8);
      final v2 = await y.write(1, payload: 9);
      expect(v1.edit, v2.edit);
      final hold = b1.store.holdSaves = Completer();
      final first = x.session.offer(document, [v1]);
      while (b1.store.saveCalls == 0) {
        await pumpEventQueue();
      }
      final second = y.session.offer(document, [v2]);
      await pumpEventQueue(times: 50);
      expect(b2.store.saveCalls, 0);
      hold.complete();
      expect(await first, [
        const Stored(Verdict.accepted, VerdictReason.checksOut),
      ]);
      // Once the first is saved, the second is another version of it.
      expect(await second, [const NotWanted()]);
      expect(b2.store.saveCalls, 0);
      expect(b2.others.single.held, v1.hash);
    }, timeout: short);

    test('three devices offering the same records all finish', () async {
      // Each waiting connection claims what it can and frees nothing,
      // so two that wait never wake each other round and round.
      final budget = RecordBudget();
      final (c1, d1) = MemoryChannel.pair();
      final (c2, d2) = MemoryChannel.pair();
      final (c3, d3) = MemoryChannel.pair();
      final x = Device(channel: c1);
      final y = Device(channel: c2);
      final z = Device(channel: c3);
      final b1 = Device(channel: d1, budget: budget, peer: 'x');
      final b2 = Device(channel: d2, budget: budget, peer: 'y');
      final b3 = Device(channel: d3, budget: budget, peer: 'z');
      b2.policy.records = b1.policy.records;
      b3.policy.records = b1.policy.records;
      final e1 = await x.write(1);
      final e2 = await x.write(2);
      for (final d in [y, z]) {
        for (final e in [e1, e2]) {
          d.store.records[(document, e.edit)] =
              x.store.records[(document, e.edit)]!;
        }
      }
      final hold = b1.store.holdSaves = Completer();
      final first = x.session.offer(document, [e1, e2]);
      while (b1.store.saveCalls == 0) {
        await pumpEventQueue();
      }
      final second = y.session.offer(document, [e1, e2]);
      final third = z.session.offer(document, [e1, e2]);
      await pumpEventQueue(times: 50);
      // The second save takes real time, as a disk would.
      b1.store.onSave = () {
        final slow = b1.store.holdSaves = Completer();
        Timer(const Duration(milliseconds: 100), slow.complete);
      };
      hold.complete();
      await Future.wait([first, second, third]);
      expect(budget.claimed, 0);
      expect(budget.checking, 0);
    }, timeout: short);

    test('a session that ends as it claims leaves nothing claimed', () async {
      for (final how in ['close', 'hang up', 'break']) {
        for (var k = 0; k < 40; k++) {
          final budget = RecordBudget();
          final (raw, theirs) = MemoryChannel.pair();
          final b = Device(channel: theirs, budget: budget, peer: 'h');
          await raw.send(helloFor(Device.limits0));
          await pumpEventQueue();
          await raw.send(offerMessage([fakeEntry(1, 100), fakeEntry(2, 100)]));
          for (var i = 0; i < k; i++) {
            await null;
          }
          switch (how) {
            case 'close':
              b.session.close();
            case 'hang up':
              raw.close();
            default:
              await raw.send([99]);
          }
          await pumpEventQueue(times: 50);
          expect(b.session.isEnded, isTrue);
          expect(budget.claimed, 0, reason: '$how after $k');
        }
      }
    }, timeout: short);

    test(
      'two made-up offers taking turns keep no record from arriving',
      () async {
        final budget = RecordBudget();
        const limits = RecordLimits(stallTime: Duration(milliseconds: 200));
        final ended = <MemoryChannel>[];
        Future<void> hostile(String name, int l, int length) async {
          final (raw, theirs) = MemoryChannel.pair();
          ended.add(raw);
          Device(channel: theirs, budget: budget, peer: name, limits: limits);
          await raw.send(helloFor(Device.limits0));
          await raw.send(offerMessage([fakeEntry(l, length)]));
          while (true) {
            final message = await raw.receive();
            if (message == null) return;
            // Dropped as stalled: offered again at once.
            if (message[0] == TransportType.answer) {
              await raw.send(offerMessage([fakeEntry(l, length)]));
            }
          }
        }

        final (c2, d2) = MemoryChannel.pair();
        final y = Device(channel: c2);
        final b = Device(
          channel: d2,
          budget: budget,
          peer: 'y',
          limits: limits,
        );
        final r1 = await y.write(1);
        final r2 = await y.write(2);
        unawaited(hostile('h1', 1, r1.length));
        await Future<void>.delayed(const Duration(milliseconds: 100));
        unawaited(hostile('h2', 2, r2.length));
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(await y.session.offer(document, [r1, r2]), [
          const Stored(Verdict.accepted, VerdictReason.checksOut),
          const Stored(Verdict.accepted, VerdictReason.checksOut),
        ]);
        expect(b.store.saveCalls, 2);
        for (final raw in ended) {
          raw.close();
        }
      },
      timeout: short,
    );

    test('two versions of one edit, the second wanted after waiting, are '
        'checked one after the other', () async {
      final budget = RecordBudget();
      final (c1, d1) = MemoryChannel.pair();
      final (c2, d2) = MemoryChannel.pair();
      final x = Device(channel: c1);
      final y = Device(channel: c2);
      final b1 = Device(channel: d1, budget: budget, peer: 'x');
      final b2 = Device(
        channel: d2,
        budget: budget,
        peer: 'y',
        limits: const RecordLimits(stallTime: Duration(milliseconds: 100)),
      );
      b2.policy.records = b1.policy.records;
      final v1 = await x.write(1, payload: 8);
      final v2 = await y.write(1, payload: 9);
      final hold = b1.store.holdSaves = Completer();
      final first = x.session.offer(document, [v1]);
      while (b1.store.saveCalls == 0) {
        await pumpEventQueue();
      }
      // Waits no longer than its stall time, so comes while the first is
      // still being saved, and waits for its turn to be checked.
      final second = y.session.offer(document, [v2]);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(b2.store.saveCalls, 0);
      hold.complete();
      expect(await first, [
        const Stored(Verdict.accepted, VerdictReason.checksOut),
      ]);
      // Checked once the first is saved: another version of it.
      expect(await second, [
        const Stored(Verdict.conflicting, VerdictReason.editDiffers),
      ]);
      expect(budget.checking, 0);
    }, timeout: short);

    test('another version of an edit held is not fetched, but told', () async {
      final (a, b) = pair();
      final one = await a.write(1);
      final mine = RecordHash(List.filled(32, 5));
      b.policy.records[one.edit] = mine;
      expect(await a.session.offer(document, [one]), [const NotWanted()]);
      expect(b.others.single, (
        document: document,
        edit: one.edit,
        offered: one.hash,
        held: mine,
      ));
      expect(b.store.saveCalls, 0);
    }, timeout: short);

    test('a peer that stops being a member gets and gives nothing', () async {
      var member = true;
      final (ca, cb) = MemoryChannel.pair();
      final a = Device(channel: ca);
      final b = Device(channel: cb, mayExchange: () => member);
      final one = await a.write(1);
      final two = await b.write(2);
      a.policy.records.remove(two.edit);
      member = false;
      expect(await a.session.offer(document, [one]), [const NotWanted()]);
      await expectLater(b.session.offer(document, [two]), throwsStateError);
      member = true;
      expect(await b.session.offer(document, [two]), [
        const Stored(Verdict.accepted, VerdictReason.checksOut),
      ]);
    }, timeout: short);

    test('a record granted before its sender stopped being a member is not '
        'saved', () async {
      var member = true;
      final (ca, cb) = MemoryChannel.pair();
      final a = Device(channel: ca);
      final b = Device(channel: cb, mayExchange: () => member);
      final one = await a.write(1);
      final gate = ca.gate = Gate();
      final offered = a.session.offer(document, [one]);
      while (!cb.sent.any((m) => m[0] == TransportType.grant)) {
        gate.release();
        await pumpEventQueue();
      }
      member = false;
      ca.gate = null;
      gate.release(100);
      expect(await offered, [const Refused(Refusal.notSaved)]);
      expect(b.store.saveCalls, 0);
    }, timeout: short);

    test(
      'a record granted is not sent once the receiver stops being a member',
      () async {
        final (ca, cb) = MemoryChannel.pair();
        // b stops being a member the moment it grants.
        final a = Device(
          channel: ca,
          mayExchange: () => !cb.sent.any((m) => m[0] == TransportType.grant),
        );
        Device(channel: cb);
        final one = await a.write(1);
        unawaited(
          a.session.offer(document, [one]).then((_) {}, onError: (_) {}),
        );
        while (!cb.sent.any((m) => m[0] == TransportType.grant)) {
          await pumpEventQueue();
        }
        await pumpEventQueue(times: 100);
        expect(ca.sent.where((m) => m[0] == TransportType.piece), isEmpty);
        a.session.close();
      },
      timeout: short,
    );

    test('an app slow to give a record holds up nothing else', () async {
      final (a, b) = pair();
      final stuck = await a.write(1);
      final toA = await b.write(2);
      a.policy.records.remove(toA.edit);
      a.store.hangOpen = true;
      unawaited(
        a.session.offer(document, [stuck]).then((_) {}, onError: (_) {}),
      );
      await pumpEventQueue(times: 100);
      // a's writer waits on its app for the first piece, yet still sends
      // its want, grant and answer for what b offers.
      expect(await b.session.offer(document, [toA]), [
        const Stored(Verdict.accepted, VerdictReason.checksOut),
      ]);
      a.session.close();
    }, timeout: short);
  });

  group('the protocol', () {
    Future<void> expectBroken(
      List<List<int>> messages, {
      bool hello = true,
    }) async {
      final by = ByHand();
      if (hello) await by.hello();
      for (final message in messages) {
        await by.raw.send(message);
      }
      expect(await by.device.session.done, SessionEnd.protocolBroken);
    }

    test('something before hello breaks it', () async {
      await expectBroken([
        offerMessage([fakeEntry(1, 10)]),
      ], hello: false);
      await expectBroken([
        [TransportType.hello, 0],
      ], hello: false);
    }, timeout: short);

    test('an empty, unknown or repeated message breaks it', () async {
      await expectBroken([[]]);
      await expectBroken([
        [7],
      ]);
      await expectBroken([
        [255, 1, 2],
      ]);
      await expectBroken([helloFor(Device.limits0)]);
    }, timeout: short);

    test('a malformed offer breaks it', () async {
      await expectBroken([offerMessage([], count: 0)]);
      await expectBroken([
        offerMessage([for (var i = 0; i < 65; i++) fakeEntry(i, 1)]),
      ]);
      await expectBroken([
        offerMessage([fakeEntry(1, 10)], count: 2),
      ]);
      await expectBroken([Uint8List(10)..[0] = TransportType.offer]);
    }, timeout: short);

    test('an offer with bytes past its entries breaks it', () async {
      await expectBroken([
        [
          ...offerMessage([fakeEntry(1, 10)]),
          0,
        ],
      ]);
    }, timeout: short);

    test('a second offer while one is open breaks it', () async {
      await expectBroken([
        offerMessage([fakeEntry(1, 10)]),
        offerMessage([fakeEntry(2, 10)]),
      ]);
    }, timeout: short);

    test('a want, grant, piece or answer out of turn breaks it', () async {
      await expectBroken([Uint8List(9)..[0] = TransportType.want]);
      await expectBroken([
        [TransportType.grant, 0],
      ]);
      await expectBroken([
        [TransportType.piece, 0, 1],
      ]);
      await expectBroken([
        [TransportType.answer, 0, 0, 0],
      ]);
    }, timeout: short);

    test('a record longer than offered breaks it', () async {
      final by = ByHand();
      await by.hello();
      await by.raw.send(offerMessage([fakeEntry(1, 100)]));
      await by.nextOf(TransportType.grant);
      await by.raw.send([TransportType.piece, 0, ...List.filled(101, 0)]);
      expect(await by.device.session.done, SessionEnd.protocolBroken);
    }, timeout: short);

    test('a piece of a record not arriving next breaks it', () async {
      final by = ByHand();
      await by.hello();
      await by.raw.send(offerMessage([fakeEntry(1, 100), fakeEntry(2, 100)]));
      await by.nextOf(TransportType.grant);
      await by.raw.send([TransportType.piece, 1, 0]);
      expect(await by.device.session.done, SessionEnd.protocolBroken);
    }, timeout: short);

    group('from a receiver', () {
      // The device offers; the test receives by hand.
      Future<(ByHand, Future<List<RecordAnswer>>)> offered(int count) async {
        final by = ByHand();
        await by.hello();
        final entries = [
          for (var l = 1; l <= count; l++) await by.device.write(l),
        ];
        final offer = by.device.session.offer(document, entries);
        await by.nextOf(TransportType.offer);
        return (by, offer);
      }

      test('a want for no entry breaks it', () async {
        final (by, offer) = await offered(1);
        await by.raw.send(
          Uint8List(9)
            ..[0] = TransportType.want
            ..[1] = 2,
        );
        expect(await by.device.session.done, SessionEnd.protocolBroken);
        await expectLater(offer, throwsA(isA<SessionEnded>()));
      }, timeout: short);

      test('a grant for one not wanted, or twice, breaks it', () async {
        var (by, offer) = await offered(2);
        await by.raw.send(
          Uint8List(9)
            ..[0] = TransportType.want
            ..[1] = 1,
        );
        await by.raw.send([TransportType.grant, 1]);
        expect(await by.device.session.done, SessionEnd.protocolBroken);
        await expectLater(offer, throwsA(isA<SessionEnded>()));
        (by, offer) = await offered(2);
        await by.raw.send(
          Uint8List(9)
            ..[0] = TransportType.want
            ..[1] = 1,
        );
        await by.raw.send([TransportType.grant, 0]);
        await by.raw.send([TransportType.grant, 0]);
        expect(await by.device.session.done, SessionEnd.protocolBroken);
        await expectLater(offer, throwsA(isA<SessionEnded>()));
      }, timeout: short);

      test('more than 4 grants unanswered breaks it', () async {
        final (by, offer) = await offered(5);
        await by.raw.send(
          Uint8List(9)
            ..[0] = TransportType.want
            ..[1] = 31,
        );
        for (var i = 0; i < 5; i++) {
          await by.raw.send([TransportType.grant, i]);
        }
        expect(await by.device.session.done, SessionEnd.protocolBroken);
        await expectLater(offer, throwsA(isA<SessionEnded>()));
      }, timeout: short);

      test(
        'an answer before the record was sent, or twice, breaks it',
        () async {
          var (by, offer) = await offered(1);
          await by.raw.send(
            Uint8List(9)
              ..[0] = TransportType.want
              ..[1] = 1,
          );
          await by.raw.send([TransportType.answer, 0, 0, 0]);
          expect(await by.device.session.done, SessionEnd.protocolBroken);
          await expectLater(offer, throwsA(isA<SessionEnded>()));
          (by, offer) = await offered(1);
          await by.raw.send(
            Uint8List(9)
              ..[0] = TransportType.want
              ..[1] = 1,
          );
          await by.raw.send([TransportType.grant, 0]);
          await by.nextOf(TransportType.piece);
          await by.raw.send([TransportType.answer, 0, 10, 0]);
          expect(await by.device.session.done, SessionEnd.protocolBroken);
          await expectLater(offer, throwsA(isA<SessionEnded>()));
        },
        timeout: short,
      );

      test('an answer given twice breaks it', () async {
        final (by, offer) = await offered(2);
        await by.raw.send(
          Uint8List(9)
            ..[0] = TransportType.want
            ..[1] = 3,
        );
        await by.raw.send([TransportType.grant, 0]);
        await by.nextOf(TransportType.piece);
        await by.raw.send([TransportType.answer, 0, 0, 0]);
        await by.raw.send([TransportType.answer, 0, 0, 0]);
        expect(await by.device.session.done, SessionEnd.protocolBroken);
        await expectLater(offer, throwsA(isA<SessionEnded>()));
      }, timeout: short);

      test('wanting nothing ends the offer at once', () async {
        final (by, offer) = await offered(2);
        await by.raw.send(Uint8List(9)..[0] = TransportType.want);
        expect(await offer, [const NotWanted(), const NotWanted()]);
      }, timeout: short);
    });

    test('random messages never throw', () async {
      final random = Random(3);
      final errors = <Object>[];
      await runZonedGuarded(() async {
        for (var run = 0; run < 200; run++) {
          final by = ByHand();
          await by.hello();
          for (var m = 0; m < 5 && !by.device.session.isEnded; m++) {
            final type = 1 + random.nextInt(8);
            await by.raw.send([
              type,
              for (var i = random.nextInt(80); i > 0; i--) random.nextInt(256),
            ]);
            await pumpEventQueue(times: 5);
          }
          by.device.session.close();
          await by.device.session.done;
        }
      }, (error, _) => errors.add(error));
      expect(errors, isEmpty);
    }, timeout: const Timeout(Duration(minutes: 1)));
  });

  group('deadlines', () {
    // Run on a fake clock, so they hold however busy the machine is.
    const quick = RecordLimits(
      stallTime: Duration(seconds: 1),
      slowTime: Duration(seconds: 5),
      slowTimePerPiece: Duration.zero,
    );

    /// Runs [body] on a fake clock with a session at one end; the test
    /// speaks the protocol by hand at the other, keeping every message.
    void onFakeClock(
      void Function(FakeAsync async, ByHand by, List<Uint8List> got) body,
    ) {
      fakeAsync((async) {
        final by = ByHand(limits: quick);
        final got = <Uint8List>[];
        void take() => by.raw.receive().then((m) {
          if (m == null) return;
          got.add(m);
          take();
        });
        take();
        by.hello();
        async.flushMicrotasks();
        body(async, by, got);
      });
    }

    List<Uint8List> of(List<Uint8List> got, int type) =>
        got.where((m) => m[0] == type).toList();

    RecordAnswer? answerTo(List<Uint8List> got, int bit) => [
      for (final m in of(got, TransportType.answer))
        if (m[1] == bit) decodeAnswer(m[2], m[3]),
    ].firstOrNull;

    test('a record that stops arriving is dropped, not the connection', () {
      onFakeClock((async, by, got) {
        by.raw.send(offerMessage([fakeEntry(1, 100), fakeEntry(2, 3)]));
        async.flushMicrotasks();
        by.raw.send([TransportType.piece, 0, 1]);
        async.elapse(const Duration(milliseconds: 999));
        expect(answerTo(got, 0), isNull);
        async.elapse(const Duration(milliseconds: 2));
        expect(answerTo(got, 0), const Refused(Refusal.stalled));
        expect(by.device.session.isEnded, isFalse);
        expect(by.device.budget.used, 3);
        // Its pieces still on the way are thrown away, and the next record
        // arrives.
        by.raw
          ..send([TransportType.piece, 0, ...List.filled(99, 0)])
          ..send([TransportType.piece, 1, 1, 2, 3]);
        async.flushMicrotasks();
        expect(answerTo(got, 1), isA<Refused>());
        expect(by.device.session.isEnded, isFalse);
        expect(by.device.budget.used, 0);
      });
    });

    test('a record that never starts is dropped too', () {
      onFakeClock((async, by, got) {
        by.raw.send(offerMessage([fakeEntry(1, 100)]));
        async.elapse(const Duration(milliseconds: 1001));
        expect(answerTo(got, 0), const Refused(Refusal.stalled));
        expect(by.device.session.isEnded, isFalse);
      });
    });

    test('one whose pieces keep coming is not dropped', () {
      onFakeClock((async, by, got) {
        by.raw.send(offerMessage([fakeEntry(1, 4)]));
        async.flushMicrotasks();
        for (var k = 0; k < 4; k++) {
          async.elapse(const Duration(milliseconds: 900));
          by.raw.send([TransportType.piece, 0, 1]);
        }
        async.flushMicrotasks();
        // Over three seconds in all, so the gap clock was reset each time.
        expect(answerTo(got, 0), isNot(const Refused(Refusal.stalled)));
        expect(answerTo(got, 0), isA<Refused>());
      });
    });

    test('one that trickles in is dropped at its deadline', () {
      onFakeClock((async, by, got) {
        by.raw.send(offerMessage([fakeEntry(1, 100)]));
        async.flushMicrotasks();
        for (var k = 0; k < 9; k++) {
          async.elapse(const Duration(milliseconds: 500));
          by.raw.send([TransportType.piece, 0, 1]);
        }
        async.elapse(const Duration(milliseconds: 600));
        expect(answerTo(got, 0), const Refused(Refusal.stalled));
        expect(by.device.session.isEnded, isFalse);
      });
    });

    test('a dropped record may not run on past its length', () {
      onFakeClock((async, by, got) {
        by.raw.send(offerMessage([fakeEntry(1, 10)]));
        async.elapse(const Duration(milliseconds: 1001));
        by.raw.send([TransportType.piece, 0, ...List.filled(11, 0)]);
        async.flushMicrotasks();
        expect(by.device.session.isEnded, isTrue);
      });
    });

    // Five pieces, read slowly from the app, and sent one at a time.
    Future<(ByHand, OfferEntry, OfferEntry, Gate)> sendingSlowly() async {
      final by = ByHand(sizes: EngramLimits(noteLimit: 16 * 1024, fileCap: 0));
      await by.hello();
      final first = await by.device.write(1, payload: 300 * 1024);
      final second = await by.device.write(2);
      by.device.store
        ..chunk = 8192
        ..chunkDelay = const Duration(milliseconds: 1);
      final gate = by.device.channel.gate = Gate()..release(2);
      return (by, first, second, gate);
    }

    Future<Uint8List> nextLetThrough(ByHand by, Gate gate, int type) {
      gate.release();
      return by.nextOf(type);
    }

    test('a sender stops sending a record dropped on the way', () async {
      final (by, first, second, gate) = await sendingSlowly();
      final offered = by.device.session.offer(document, [first, second]);
      await nextLetThrough(by, gate, TransportType.offer);
      await by.raw.send(
        Uint8List(9)
          ..[0] = TransportType.want
          ..[1] = 3,
      );
      await by.raw.send([TransportType.grant, 0]);
      await by.raw.send([TransportType.grant, 1]);
      expect((await nextLetThrough(by, gate, TransportType.piece))[1], 0);
      // Dropped as a receiver drops a stall, while its app is mid-read.
      await by.raw.send([TransportType.answer, 0, 9, 0]);
      var ofFirst = 0;
      Uint8List piece;
      while ((piece = await nextLetThrough(by, gate, TransportType.piece))[1] ==
          0) {
        ofFirst++;
      }
      // At most the piece already read was still to go.
      expect(ofFirst, lessThanOrEqualTo(1));
      expect(piece.length - 2, second.length);
      gate.release(100);
      await by.raw.send([TransportType.answer, 1, 0, 0]);
      expect(await offered, [
        const Refused(Refusal.stalled),
        const Stored(Verdict.accepted, VerdictReason.checksOut),
      ]);
      expect(by.device.session.isEnded, isFalse);
      expect(await by.device.session.offer(document, [first]), [
        const Refused(Refusal.refusedBefore),
      ]);
    }, timeout: short);

    test('no piece of a dropped record follows the next offer', () async {
      final (by, first, second, gate) = await sendingSlowly();
      final offered = by.device.session.offer(document, [first]);
      await nextLetThrough(by, gate, TransportType.offer);
      await by.raw.send(
        Uint8List(9)
          ..[0] = TransportType.want
          ..[1] = 1,
      );
      await by.raw.send([TransportType.grant, 0]);
      await nextLetThrough(by, gate, TransportType.piece);
      // Let the next piece be read from the app, then drop the record.
      await pumpEventQueue(times: 50);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await by.raw.send([TransportType.answer, 0, 9, 0]);
      expect(await offered, [const Refused(Refusal.stalled)]);
      final next = by.device.session.offer(document, [second]);
      gate.release(100);
      final message = await by.nextOf(TransportType.offer);
      expect(message[0], TransportType.offer);
      // Nothing more until this offer is answered.
      await pumpEventQueue(times: 50);
      await by.raw.send(Uint8List(9)..[0] = TransportType.want);
      expect(await next, [const NotWanted()]);
      final sent = by.device.channel.sent;
      final lastOffer = sent.lastIndexWhere((m) => m[0] == TransportType.offer);
      final pieces = sent
          .skip(lastOffer + 1)
          .where((m) => m[0] == TransportType.piece)
          .toList();
      expect(pieces, isEmpty);
    }, timeout: short);

    test('offers go on after a record dropped while being read', () async {
      // The next piece is read from the app while a want waits at the gate,
      // and its record is dropped meanwhile. Whether that piece leaves
      // before the next offer depends on timing, so this shows only that the
      // session goes on, and nothing of the record follows the new offer.
      final (by, first, second, gate) = await sendingSlowly();
      final third = await by.device.write(3);
      by.device.policy.records.remove(editAt(9));
      final offered = by.device.session.offer(document, [first]);
      await nextLetThrough(by, gate, TransportType.offer);
      await by.raw.send(
        Uint8List(9)
          ..[0] = TransportType.want
          ..[1] = 1,
      );
      await by.raw.send([TransportType.grant, 0]);
      await nextLetThrough(by, gate, TransportType.piece);
      // An offer to the device, so it has a want to send; the gate holds it.
      await by.raw.send(offerMessage([fakeEntry(9, 50)]));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await by.raw.send([TransportType.answer, 0, 9, 0]);
      expect(await offered, [const Refused(Refusal.stalled)]);
      final next = by.device.session.offer(document, [second, third]);
      // Queued behind the held want and grant, ahead of the piece read.
      await pumpEventQueue(times: 50);
      gate.release(1000);
      await by.nextOf(TransportType.offer);
      await by.raw.send(Uint8List(9)..[0] = TransportType.want);
      expect(await next, [const NotWanted(), const NotWanted()]);
      final sent = by.device.channel.sent;
      final lastOffer = sent.lastIndexWhere((m) => m[0] == TransportType.offer);
      expect(
        sent.skip(lastOffer + 1).where((m) => m[0] == TransportType.piece),
        isEmpty,
      );
      expect(by.device.session.isEnded, isFalse);
    }, timeout: short);

    test(
      'an answer other than stalled before a record is sent breaks it',
      () async {
        final (by, first, _, gate) = await sendingSlowly();
        final offered = by.device.session.offer(document, [first]);
        await nextLetThrough(by, gate, TransportType.offer);
        await by.raw.send(
          Uint8List(9)
            ..[0] = TransportType.want
            ..[1] = 1,
        );
        await by.raw.send([TransportType.grant, 0]);
        await nextLetThrough(by, gate, TransportType.piece);
        await by.raw.send([TransportType.answer, 0, 0, 0]);
        expect(await by.device.session.done, SessionEnd.protocolBroken);
        await expectLater(offered, throwsA(isA<SessionEnded>()));
      },
      timeout: short,
    );

    test('a stalled answer for a record not granted breaks it', () async {
      final by = ByHand();
      await by.hello();
      final first = await by.device.write(1);
      final offered = by.device.session.offer(document, [first]);
      await by.nextOf(TransportType.offer);
      await by.raw.send(
        Uint8List(9)
          ..[0] = TransportType.want
          ..[1] = 1,
      );
      await by.raw.send([TransportType.answer, 0, 9, 0]);
      expect(await by.device.session.done, SessionEnd.protocolBroken);
      await expectLater(offered, throwsA(isA<SessionEnded>()));
    }, timeout: short);

    test('the defaults are question 8\'s', () {
      const limits = RecordLimits();
      expect(limits.slowTime, const Duration(seconds: 10));
      expect(limits.slowTimePerPiece, const Duration(seconds: 1));
      expect(limits.stallTime, const Duration(seconds: 10));
      expect(limits.saveTime, const Duration(seconds: 30));
      expect(limits.refusedRemembered, 1024);
    });
  });

  group('ending', () {
    test('closing ends both sides, and a waiting offer', () async {
      final (a, b) = pair();
      final entries = [await a.write(1)];
      b.store.holdSaves = Completer();
      final offer = expectLater(
        a.session.offer(document, entries),
        throwsA(isA<SessionEnded>()),
      );
      await pumpEventQueue(times: 100);
      a.session.close();
      expect(await a.session.done, SessionEnd.closed);
      expect(await b.session.done, SessionEnd.lost);
      await offer;
      await expectLater(
        a.session.offer(document, entries),
        throwsA(isA<SessionEnded>()),
      );
    }, timeout: short);

    test('a record the app cannot read ends it, and is reported', () async {
      final (a, _) = pair();
      final entry = await a.write(1);
      a.store.records.remove((document, entry.edit));
      await expectLater(
        a.session.offer(document, [entry]),
        throwsA(isA<SessionEnded>()),
      );
      expect(await a.session.done, SessionEnd.appFailed);
      expect(a.errors, isNotEmpty);
    }, timeout: short);

    test(
      'an app that fails to open a record ends it, and is reported',
      () async {
        final (a, _) = pair();
        final entry = await a.write(1);
        a.store.failOpen = StateError('gone');
        await expectLater(
          a.session.offer(document, [entry]),
          throwsA(isA<SessionEnded>()),
        );
        expect(await a.session.done, SessionEnd.appFailed);
        expect(a.errors.single, isA<StateError>());
      },
      timeout: short,
    );

    test('a record shorter than its length ends it', () async {
      final (a, _) = pair();
      final entry = await a.write(1);
      final long = (
        edit: entry.edit,
        hash: entry.hash,
        length: entry.length + 1,
      );
      await expectLater(
        a.session.offer(document, [long]),
        throwsA(isA<SessionEnded>()),
      );
      expect(await a.session.done, SessionEnd.appFailed);
    }, timeout: short);
  });
}
