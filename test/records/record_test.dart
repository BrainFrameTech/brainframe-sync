// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:brainframe_sync/src/connection/ensemble_id.dart';
import 'package:brainframe_sync/src/connection/limits.dart';
import 'package:brainframe_sync/src/crdt_types.dart';
import 'package:brainframe_sync/src/records/document_id.dart';
import 'package:brainframe_sync/src/records/engram_limits.dart';
import 'package:brainframe_sync/src/records/record_check.dart';
import 'package:brainframe_sync/src/records/record_format.dart';
import 'package:brainframe_sync/src/records/record_keys.dart';
import 'package:brainframe_sync/src/records/record_seal.dart';
import 'package:cryptography/cryptography.dart';
import 'package:test/test.dart';

Uint8List hex(String text) => Uint8List.fromList([
  for (var i = 0; i < text.length; i += 2)
    int.parse(text.substring(i, i + 2), radix: 16),
]);

String toHex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

/// The app's side, held in memory, with answers a test can change.
final class FakePolicy implements RecordPolicy {
  final signers = <PeerId, Signer>{};
  final keys = <KeyId, EngramKey>{};
  final records = <OperationId, RecordHash>{};
  Completer<void>? hold;
  Object? fail;
  int? answerOnly;
  final asked = <DocumentId>[];

  Future<void> _wait() async {
    if (fail case final error?) throw error;
    await hold?.future;
  }

  @override
  Future<Signer?> signerOf(EnsembleId engram, PeerId writer) async {
    await _wait();
    return signers[writer];
  }

  @override
  Future<EngramKey?> engramKey(EnsembleId engram, KeyId id) async {
    await _wait();
    return keys[id];
  }

  @override
  Future<List<RecordHash?>> held(
    EnsembleId engram,
    DocumentId document,
    List<OperationId> edits,
  ) async {
    await _wait();
    asked.add(document);
    final answer = [for (final edit in edits) records[edit]];
    return answerOnly == null ? answer : answer.take(answerOnly!).toList();
  }
}

final engram = EnsembleId([1, 2, 3, 4]);
final document = DocumentId.parseUlid('01ARZ3NDEKTSV4RRFFQ69G5FAV');
final limits = EngramLimits(noteLimit: 4096, fileCap: 1 << 20);
final writerId = PeerId.parse('6f1c2a7e-3b5d-4e8f-9a01-23456789abcd');

OperationId editAt(int l, [PeerId? peer]) =>
    OperationId(peer ?? writerId, HybridLogicalClock(l: l, c: 0));

Change changeOf(OperationId id, Set<OperationId> deps, [int payload = 8]) =>
    Change.fromPayloadBytes(
      id: id,
      deps: deps,
      author: id.peerId,
      payloadBytes: Uint8List(payload),
    );

Uint8List flipped(Uint8List bytes, int at, [int bit = 0]) =>
    Uint8List.fromList(bytes)..[at] ^= 1 << bit;

void main() {
  late SigningKeyPair writer;
  late EngramKey key;
  late FakePolicy policy;
  late RecordChecker checker;
  late List<Object> appErrors;

  setUpAll(() async {
    writer = await SigningKeyPair.fromSeed(List.generate(32, (i) => i));
    key = EngramKey(
      KeyId(List.filled(16, 7)),
      List.generate(32, (i) => 100 + i),
    );
  });

  setUp(() {
    policy = FakePolicy()
      ..signers[writerId] = (
        key: writer.publicKey,
        standing: WriterStanding.writer,
      )
      ..keys[key.id] = key;
    appErrors = [];
    checker = RecordChecker(
      policy: policy,
      onAppError: (error, _) => appErrors.add(error),
      limits: const ConnectionLimits(
        handshakeTime: Duration(milliseconds: 200),
        appQuestions: 4,
      ),
    );
  });

  Future<SealedRecord> seal(
    Change change, {
    Map<OperationId, RecordHash> dependencies = const {},
    SigningKeyPair? signer,
    EngramKey? sealKey,
    EnsembleId? inEngram,
  }) => sealEditRecord(
    engram: inEngram ?? engram,
    document: document,
    change: change,
    dependencies: dependencies,
    key: sealKey ?? key,
    signer: signer ?? writer,
    limits: limits,
  );

  Future<RecordCheck> check(Uint8List record, [EngramLimits? sizes]) =>
      checker.check(record, engram: engram, engramLimits: sizes ?? limits);

  group('what the format rests on', () {
    test("crdt_lf's change schema is still 2", () {
      // Format 0 pins the schema. If this fails, crdt_lf changed what it
      // writes: a new schema needs a new format version, decided on purpose.
      expect(Change.schemaVersion, changeSchema);
      // A change crdt_lf 3.5.0 wrote: "hi" typed, then "!".
      final golden = hex(
        '02016f1c2a7e3b5d4e8f9a0123456789abcd01a2c6ca435c00006f1c2a7e3b5d4e8f'
        '9a0123456789abcd01a2c6ca433f000043144352445446756775655465787448616e'
        '646c6572047465787400016f1c2a7e3b5d4e8f9a0123456789abcd010001016f1c2a'
        '7e3b5d4e8f9a0123456789abcd020121',
      );
      final change = Change.fromBytes(golden);
      expect(change.id.peerId, writerId);
      expect(change.deps, hasLength(1));
      expect(change.toBytes(), golden);
    });

    test('XChaCha20-Poly1305 matches the published test vector', () async {
      // draft-irtf-cfrg-xchacha-03, appendix A.3.1.
      final box = await Xchacha20.poly1305Aead().encrypt(
        hex(
          '4c616469657320616e642047656e746c656d656e206f662074686520636c6173'
          '73206f66202739393a204966204920636f756c64206f6666657220796f75206f'
          '6e6c79206f6e652074697020666f7220746865206675747572652c2073756e73'
          '637265656e20776f756c642062652069742e',
        ),
        secretKey: SecretKey(
          hex(
            '808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e9f',
          ),
        ),
        nonce: hex('404142434445464748494a4b4c4d4e4f5051525354555657'),
        aad: hex('50515253c0c1c2c3c4c5c6c7'),
      );
      expect(
        toHex(box.cipherText),
        'bd6d179d3e83d43b9576579493c0e939572a1700252bfaccbed2902c21396cbb'
        '731c7f1b0b4aa6440bf3a82f4eda7e39ae64c6708c54c216cb96b72e1213b452'
        '2f8c9ba40db5d945b11b69b982c1bb9e3f3fac2bc369488f76b2383565d3fff9'
        '21f9664c97637da9768812f615c68b13b52e',
      );
      expect(toHex(box.mac.bytes), 'c0875924c1c7987947deafd8780acf49');
    });

    test('a document ID reads and writes a ULID', () {
      expect(toHex(document.bytes), '01563e3ab5d3d6764c61efb99302bd5b');
      expect(document.toUlid(), '01ARZ3NDEKTSV4RRFFQ69G5FAV');
      expect(DocumentId.parseUlid('01arz3ndektsv4rrffq69g5fav'), document);
      expect(
        () => DocumentId.parseUlid('8ZZZZZZZZZZZZZZZZZZZZZZZZZ'),
        throwsFormatException,
      );
      expect(
        () => DocumentId.parseUlid('01ARZ3NDEKTSV4RRFFQ69G5FA'),
        throwsFormatException,
      );
      expect(
        () => DocumentId.parseUlid('01ARZ3NDEKTSV4RRFFQ69G5FAU'),
        throwsFormatException,
      );
    });

    test('version 255 is kept for a longer version number', () {
      // No format may take it as its own: it is the way past 254 versions.
      expect(recordFormatVersion, isNot(extendedVersion));
      expect(extendedVersion, 255);
      expect(
        () => RecordHeader.lengthOf(Uint8List.fromList([extendedVersion])),
        throwsA(
          isA<HeaderException>().having(
            (e) => e.problem,
            'problem',
            HeaderProblem.unknownFormat,
          ),
        ),
      );
    });

    test('the caps follow from the note limit', () {
      final most = EngramLimits(noteLimit: 128 * 1024, fileCap: 0);
      expect(most.bodyCap, 3 * 1024 * 1024);
      expect(most.recordCap, 3 * 1024 * 1024 + 8 * 1024);
      expect(
        () => EngramLimits(noteLimit: 128 * 1024 + 1, fileCap: 0),
        throwsArgumentError,
      );
      expect(() => EngramLimits(noteLimit: 0, fileCap: 0), throwsArgumentError);
      expect(
        () => EngramLimits(noteLimit: 1, fileCap: -1),
        throwsArgumentError,
      );
    });

    test('the largest header fits the room the cap leaves it', () {
      final most =
          3 + 64 + 16 + 24 + 1 + maxDependencies * 56 + 16 + 24 + 4 + 32 + 64;
      expect(most, lessThanOrEqualTo(EngramLimits.headerRoom));
    });
  });

  test('IDs, keys and hashes hold exactly their bytes', () async {
    expect(() => DocumentId([1]), throwsArgumentError);
    expect(() => KeyId([1]), throwsArgumentError);
    expect(() => SigningKey([1]), throwsArgumentError);
    expect(() => RecordHash([1]), throwsArgumentError);
    expect(() => EngramKey(key.id, [1]), throwsArgumentError);
    await expectLater(SigningKeyPair.fromSeed([1]), throwsArgumentError);
    expect(
      () => RecordHeader.encodeStart(
        engram: engram,
        document: document,
        edit: editAt(1),
        dependencies: const [],
        keyId: key.id,
        nonce: [1],
      ),
      throwsArgumentError,
    );
    expect({document, DocumentId(document.bytes)}, hasLength(1));
    expect({key.id, KeyId(key.id.bytes)}, hasLength(1));
    expect({
      writer.publicKey,
      SigningKey(writer.publicKey.bytes),
    }, hasLength(1));
    expect(document.toString(), contains('01ARZ3NDEKTSV4RRFFQ69G5FAV'));
    expect(RecordHash(List.filled(32, 0xab)).toString(), 'ab' * 32);
    final fresh = EngramKey.generate();
    expect(fresh.secret, hasLength(32));
    expect(fresh.id, isNot(EngramKey.generate().id));
    expect(
      (await SigningKeyPair.generate()).publicKey,
      isNot(writer.publicKey),
    );
  });

  group('a record', () {
    test('has one fixed form, byte for byte', () async {
      // Ed25519 is deterministic, so a fixed key, nonce and change give fixed
      // bytes. If this fails, format 0 changed.
      final dependency = editAt(1);
      final sealed = await sealEditRecord(
        engram: engram,
        document: document,
        change: changeOf(editAt(2), {dependency}, 4),
        dependencies: {dependency: RecordHash(List.filled(32, 9))},
        key: key,
        signer: writer,
        limits: limits,
        nonce: () => List.generate(24, (i) => 200 + i),
      );
      expect(sealed.bytes, hasLength(315));
      expect(
        toHex((await Sha256().hash(sealed.bytes)).bytes),
        '4737097e98cd4df19aacfa2320e336ee17677811f92f193a982c4ca48068a92e',
      );
    });

    test('is accepted, and its header read back', () async {
      final dependency = editAt(1);
      policy.records[dependency] = RecordHash(List.filled(32, 9));
      final sealed = await seal(
        changeOf(editAt(2), {dependency}),
        dependencies: {dependency: RecordHash(List.filled(32, 9))},
      );
      final result = await check(sealed.bytes);
      expect(result.verdict, Verdict.accepted);
      expect(result.reason, VerdictReason.checksOut);
      expect(result.hash, sealed.hash);
      expect(result.change!.id, editAt(2));
      final header = result.header!;
      expect(header.engram, engram);
      expect(header.document, document);
      expect(header.edit, editAt(2));
      expect(header.dependencies.single.edit, dependency);
      expect(header.keyId, key.id);
      expect(header.length + header.bodyLength, sealed.bytes.length);
    });

    test(
      'names its dependencies in order, whatever order they come in',
      () async {
        final deps = {
          for (var l = 9; l >= 1; l--)
            editAt(l): RecordHash(List.filled(32, l)),
        };
        policy.records.addAll(deps);
        final sealed = await seal(
          changeOf(editAt(10), deps.keys.toSet()),
          dependencies: deps,
        );
        final result = await check(sealed.bytes);
        expect(result.verdict, Verdict.accepted);
        expect(
          [for (final d in result.header!.dependencies) d.edit.hlc.l],
          [1, 2, 3, 4, 5, 6, 7, 8, 9],
        );
      },
    );

    test('is never the same twice: each gets its own nonce', () async {
      final change = changeOf(editAt(1), {});
      final a = await seal(change);
      final b = await seal(change);
      expect(a.bytes, isNot(b.bytes));
    });
  });

  group('sealing refuses', () {
    test('dependencies other than the change names', () async {
      final change = changeOf(editAt(2), {editAt(1)});
      await expectLater(seal(change), throwsArgumentError);
      await expectLater(
        seal(change, dependencies: {editAt(3): RecordHash(List.filled(32, 0))}),
        throwsArgumentError,
      );
    });

    test('more than 128 dependencies', () async {
      final deps = {
        for (var l = 1; l <= 129; l++)
          editAt(l): RecordHash(List.filled(32, 0)),
      };
      await expectLater(
        seal(changeOf(editAt(200), deps.keys.toSet()), dependencies: deps),
        throwsArgumentError,
      );
    });

    test('a change larger than the engram allows', () async {
      await expectLater(
        seal(changeOf(editAt(1), {}, limits.bodyCap)),
        throwsArgumentError,
      );
    });
  });

  group('each verdict', () {
    Future<void> expectVerdict(
      FutureOr<Uint8List> record,
      Verdict verdict,
      VerdictReason reason, [
      EngramLimits? sizes,
    ]) async {
      final result = await check(await record, sizes);
      expect((result.verdict, result.reason), (verdict, reason));
    }

    Future<Uint8List> plain([int l = 1]) async =>
        (await seal(changeOf(editAt(l), {}))).bytes;

    test('rejected: a format this device does not know', () async {
      final record = await plain();
      await expectVerdict(
        Uint8List.fromList(record)..[0] = extendedVersion,
        Verdict.rejected,
        VerdictReason.unknownFormat,
      );
      await expectVerdict(
        Uint8List.fromList(record)..[0] = 1,
        Verdict.rejected,
        VerdictReason.unknownFormat,
      );
      await expectVerdict(
        Uint8List.fromList(record)..[1] = 2,
        Verdict.rejected,
        VerdictReason.unknownFormat,
      );
    });

    test('rejected: bytes past the end', () async {
      await expectVerdict(
        Uint8List.fromList([...await plain(), 0]),
        Verdict.rejected,
        VerdictReason.malformed,
      );
    });

    test('rejected: dependencies out of order or named twice', () async {
      // Sorted on the way out, so made by hand: swap two in a sealed record.
      final a = editAt(1);
      final b = editAt(2);
      final deps = {
        a: RecordHash(List.filled(32, 1)),
        b: RecordHash(List.filled(32, 2)),
      };
      final record = (await seal(
        changeOf(editAt(3), {a, b}),
        dependencies: deps,
      )).bytes;
      final first = 3 + engram.bytes.length + 16 + 24 + 1;
      final swapped = Uint8List.fromList(record)
        ..setRange(first, first + 56, record, first + 56)
        ..setRange(first + 56, first + 112, record, first);
      await expectVerdict(swapped, Verdict.rejected, VerdictReason.malformed);
      final twice = Uint8List.fromList(record)
        ..setRange(first + 56, first + 112, record, first);
      await expectVerdict(twice, Verdict.rejected, VerdictReason.malformed);
    });

    test('rejected: an edit that depends on itself', () async {
      final self = editAt(5);
      final record = (await sealRecordBody(
        engram: engram,
        document: document,
        edit: self,
        dependencies: [(edit: self, hash: RecordHash(List.filled(32, 0)))],
        body: changeOf(self, {}).toBytes(),
        key: key,
        signer: writer,
      )).bytes;
      await expectVerdict(record, Verdict.rejected, VerdictReason.malformed);
    });

    test('rejected: another engram', () async {
      await expectVerdict(
        (await seal(changeOf(editAt(1), {}), inEngram: EnsembleId([9]))).bytes,
        Verdict.rejected,
        VerdictReason.wrongEngram,
      );
    });

    test('rejected: a body larger than this engram allows', () async {
      await expectVerdict(
        (await seal(changeOf(editAt(1), {}, 2000))).bytes,
        Verdict.rejected,
        VerdictReason.tooLarge,
        EngramLimits(noteLimit: 64, fileCap: 0),
      );
    });

    test(
      'rejected: a signer nobody knows, a reader, a removed member',
      () async {
        final record = await plain();
        policy.signers.clear();
        await expectVerdict(
          record,
          Verdict.rejected,
          VerdictReason.unknownSigner,
        );
        policy.signers[writerId] = (
          key: writer.publicKey,
          standing: WriterStanding.reader,
        );
        await expectVerdict(record, Verdict.rejected, VerdictReason.notAWriter);
        policy.signers[writerId] = (
          key: writer.publicKey,
          standing: WriterStanding.removed,
        );
        await expectVerdict(
          record,
          Verdict.rejected,
          VerdictReason.removedWriter,
        );
      },
    );

    test(
      'rejected: a forgery is not told apart by its signer\'s standing',
      () async {
        // Anyone can name a removed member in a header; only a signature shows
        // that member wrote it.
        final forger = await SigningKeyPair.generate();
        final record = (await seal(
          changeOf(editAt(1), {}),
          signer: forger,
        )).bytes;
        for (final standing in WriterStanding.values) {
          policy.signers[writerId] = (
            key: writer.publicKey,
            standing: standing,
          );
          await expectVerdict(
            record,
            Verdict.rejected,
            VerdictReason.badSignature,
          );
        }
      },
    );

    test('the app is asked about edits in the record\'s own note', () async {
      final other = DocumentId.parseUlid('01BX5ZZKBKACTAV9WEVGEMMVRZ');
      final record = (await sealEditRecord(
        engram: engram,
        document: other,
        change: changeOf(editAt(1), {}),
        dependencies: const {},
        key: key,
        signer: writer,
        limits: limits,
      )).bytes;
      await check(record);
      expect(policy.asked, [other]);
    });

    test('rejected: signed by someone other than the edit\'s peer', () async {
      final other = await SigningKeyPair.generate();
      await expectVerdict(
        (await seal(changeOf(editAt(1), {}), signer: other)).bytes,
        Verdict.rejected,
        VerdictReason.badSignature,
      );
    });

    test('rejected: a body swapped for another', () async {
      final a = await plain(1);
      final b = await plain(2);
      final header = RecordHeader.lengthOf(a)!;
      final mixed = Uint8List.fromList([
        ...a.sublist(0, header),
        ...b.sublist(header),
      ]);
      await expectVerdict(mixed, Verdict.rejected, VerdictReason.bodyAltered);
    });

    test('rejected: a body that does not open with the key it names', () async {
      final impostor = EngramKey(key.id, List.filled(32, 1));
      await expectVerdict(
        (await seal(changeOf(editAt(1), {}), sealKey: impostor)).bytes,
        Verdict.rejected,
        VerdictReason.cannotDecrypt,
      );
    });

    Future<Uint8List> raw(
      List<int> body, {
      OperationId? edit,
      List<Dependency> deps = const [],
    }) async => (await sealRecordBody(
      engram: engram,
      document: document,
      edit: edit ?? editAt(1),
      dependencies: deps,
      body: Uint8List.fromList(body),
      key: key,
      signer: writer,
    )).bytes;

    test('rejected: a body that is not a change', () async {
      await expectVerdict(
        raw([]),
        Verdict.rejected,
        VerdictReason.malformedChange,
      );
      await expectVerdict(
        raw([2]),
        Verdict.rejected,
        VerdictReason.malformedChange,
      );
      await expectVerdict(
        raw([...changeOf(editAt(1), {}).toBytes(), 0]),
        Verdict.rejected,
        VerdictReason.malformedChange,
      );
    });

    test('rejected: a dependency count no change could have', () async {
      // 2^35 dependencies, as a varint: crdt_lf would multiply it out.
      await expectVerdict(
        raw([2, 0x80, 0x80, 0x80, 0x80, 0x01, ...List.filled(64, 0)]),
        Verdict.rejected,
        VerdictReason.malformedChange,
      );
      await expectVerdict(
        raw([2, 0x81, 0x01, ...List.filled(64, 0)]),
        Verdict.rejected,
        VerdictReason.malformedChange,
      );
    });

    test('rejected: a change that names more than 128 dependencies', () async {
      // It fits in its body, so only the count can refuse it before 129 IDs
      // are read. The header names none, which would also fail to match.
      final deps = {for (var l = 1; l <= 129; l++) editAt(l)};
      await expectVerdict(
        raw(changeOf(editAt(200), deps).toBytes(), edit: editAt(200)),
        Verdict.rejected,
        VerdictReason.malformedChange,
      );
    });

    test('rejected: a change whose IDs are not the header\'s', () async {
      await expectVerdict(
        raw(changeOf(editAt(2), {}).toBytes()),
        Verdict.rejected,
        VerdictReason.changeMismatch,
      );
      await expectVerdict(
        raw(changeOf(editAt(2), {editAt(1)}).toBytes(), edit: editAt(2)),
        Verdict.rejected,
        VerdictReason.changeMismatch,
      );
      policy.records[editAt(3)] = RecordHash(List.filled(32, 0));
      await expectVerdict(
        raw(
          changeOf(editAt(2), {editAt(1)}).toBytes(),
          edit: editAt(2),
          deps: [(edit: editAt(3), hash: RecordHash(List.filled(32, 0)))],
        ),
        Verdict.rejected,
        VerdictReason.changeMismatch,
      );
    });

    test('quarantined: a key this device does not have yet', () async {
      final record = await plain();
      policy.keys.clear();
      final result = await check(record);
      expect(
        (result.verdict, result.reason),
        (Verdict.quarantined, VerdictReason.unknownKey),
      );
      expect(result.hash, isNotNull);
    });

    test('quarantined: a change schema this device does not know', () async {
      final body = changeOf(editAt(1), {}).toBytes()..[0] = 3;
      await expectVerdict(
        raw(body),
        Verdict.quarantined,
        VerdictReason.unknownSchema,
      );
    });

    test('duplicate: the same record again', () async {
      final sealed = await seal(changeOf(editAt(1), {}));
      policy.records[editAt(1)] = sealed.hash;
      await expectVerdict(
        sealed.bytes,
        Verdict.duplicate,
        VerdictReason.alreadyHeld,
      );
    });

    test(
      'conflicting: the same change sealed twice, under another nonce',
      () async {
        // A second sealing differs in nonce, so it is another record with
        // another hash: a writer seals each change once.
        final change = changeOf(editAt(1), {});
        final first = await seal(change);
        policy.records[editAt(1)] = first.hash;
        final again = await seal(change);
        final result = await check(again.bytes);
        expect(
          (result.verdict, result.reason),
          (Verdict.conflicting, VerdictReason.editDiffers),
        );
        expect(result.differing, editAt(1));
      },
    );

    test(
      'conflicting: an edit it builds on, held under another hash',
      () async {
        final dependency = editAt(1);
        policy.records[dependency] = RecordHash(List.filled(32, 1));
        final result = await check(
          (await seal(
            changeOf(editAt(2), {dependency}),
            dependencies: {dependency: RecordHash(List.filled(32, 2))},
          )).bytes,
        );
        expect(
          (result.verdict, result.reason),
          (Verdict.conflicting, VerdictReason.dependencyDiffers),
        );
        expect(result.differing, dependency);
        expect(result.change, isNotNull);
      },
    );

    test('pending: what it builds on is not held yet', () async {
      final a = editAt(1);
      final b = editAt(2);
      policy.records[a] = RecordHash(List.filled(32, 1));
      final result = await check(
        (await seal(
          changeOf(editAt(3), {a, b}),
          dependencies: {
            a: RecordHash(List.filled(32, 1)),
            b: RecordHash(List.filled(32, 2)),
          },
        )).bytes,
      );
      expect(
        (result.verdict, result.reason),
        (Verdict.pending, VerdictReason.dependenciesMissing),
      );
      expect(result.missing, [b]);
    });
  });

  group('no damage gets through', () {
    test(
      'every cut-short record is rejected',
      () async {
        final record = (await seal(
          changeOf(editAt(2), {editAt(1)}),
          dependencies: {editAt(1): RecordHash(List.filled(32, 1))},
        )).bytes;
        for (var length = 0; length < record.length; length++) {
          final result = await check(Uint8List.sublistView(record, 0, length));
          expect(result.verdict, Verdict.rejected, reason: 'cut to $length');
        }
      },
      timeout: const Timeout(Duration(minutes: 1)),
    );

    test(
      'every changed byte is rejected',
      () async {
        policy.records[editAt(1)] = RecordHash(List.filled(32, 1));
        final record = (await seal(
          changeOf(editAt(2), {editAt(1)}),
          dependencies: {editAt(1): RecordHash(List.filled(32, 1))},
        )).bytes;
        expect((await check(record)).verdict, Verdict.accepted);
        for (var at = 0; at < record.length; at++) {
          final result = await check(flipped(record, at, at % 8));
          expect(result.verdict, Verdict.rejected, reason: 'byte $at changed');
        }
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );
  });

  group('random bytes', () {
    test(
      'as a record are rejected, and never throw',
      () async {
        final random = Random(1);
        List<int> bytes(int n) => [
          for (var i = 0; i < n; i++) random.nextInt(256),
        ];
        for (var i = 0; i < 2000; i++) {
          // Half start like a header, so they get past the first bytes.
          final record = Uint8List.fromList([
            if (i.isEven) ...[0, 1, 4, ...engram.bytes],
            ...bytes(random.nextInt(400)),
          ]);
          final result = await check(record);
          expect(result.verdict, Verdict.rejected, reason: 'try $i');
        }
      },
      timeout: const Timeout(Duration(minutes: 1)),
    );

    test(
      'as an opened body are rejected or quarantined, never throw',
      () async {
        final random = Random(2);
        List<int> bytes(int n) => [
          for (var i = 0; i < n; i++) random.nextInt(256),
        ];
        for (var i = 0; i < 300; i++) {
          final body = [
            if (i % 3 != 0) changeSchema,
            if (i % 3 == 1) ...[random.nextInt(3), ...editAt(1).toUint8List()],
            ...bytes(random.nextInt(200)),
          ];
          final result = await check(
            (await sealRecordBody(
              engram: engram,
              document: document,
              edit: editAt(1),
              dependencies: const [],
              body: Uint8List.fromList(body),
              key: key,
              signer: writer,
            )).bytes,
          );
          expect(
            result.verdict,
            body.isNotEmpty && body[0] != changeSchema
                ? Verdict.quarantined
                : Verdict.rejected,
            reason: 'try $i',
          );
        }
      },
      timeout: const Timeout(Duration(minutes: 1)),
    );
  });

  group('reading a header', () {
    test('refuses a count over 128 from the first bytes', () {
      final prefix = Uint8List(3 + 4 + 16 + 24 + 1)
        ..[1] = editRecordType
        ..[2] = 4
        ..[3 + 4 + 16 + 24] = 129;
      expect(
        () => RecordHeader.lengthOf(prefix),
        throwsA(
          isA<HeaderException>().having(
            (e) => e.problem,
            'problem',
            HeaderProblem.malformed,
          ),
        ),
      );
      prefix[3 + 4 + 16 + 24] = 128;
      expect(
        RecordHeader.lengthOf(prefix),
        48 + 128 * 56 + 16 + 24 + 4 + 32 + 64,
      );
    });

    test('refuses an engram of no bytes or too many', () {
      for (final length in [0, 65, 255]) {
        expect(
          () => RecordHeader.lengthOf(Uint8List.fromList([0, 1, length])),
          throwsA(isA<HeaderException>()),
        );
      }
    });

    test('needs only a few bytes to tell its length', () {
      expect(RecordHeader.lengthOf(Uint8List(0)), isNull);
      expect(RecordHeader.lengthOf(Uint8List.fromList([0])), isNull);
      expect(RecordHeader.lengthOf(Uint8List.fromList([0, 1, 4])), isNull);
    });

    test(
      'rejects a claimed body of 4 GB without reading further',
      () async {
        final record = Uint8List.fromList(
          (await seal(changeOf(editAt(1), {}))).bytes,
        );
        final lengthAt = RecordHeader.lengthOf(record)! - 64 - 32 - 4;
        record.setRange(lengthAt, lengthAt + 4, [0xff, 0xff, 0xff, 0xff]);
        final result = await check(record);
        expect(
          (result.verdict, result.reason),
          (Verdict.rejected, VerdictReason.tooLarge),
        );
      },
      timeout: const Timeout(Duration(seconds: 10)),
    );

    test(
      'rejects a signed header whose body is too short for its tag',
      () async {
        // Signed properly, so only the length check can refuse it.
        final body = Uint8List(tagLength - 1);
        final start = RecordHeader.encodeStart(
          engram: engram,
          document: document,
          edit: editAt(1),
          dependencies: const [],
          keyId: key.id,
          nonce: Uint8List(nonceLength),
        );
        final signed = RecordHeader.encodeSigned(
          start,
          body.length,
          RecordHash((await Sha256().hash(body)).bytes),
        );
        final record = Uint8List.fromList([
          ...signed,
          ...await writer.sign([...signingContext, ...signed]),
          ...body,
        ]);
        final result = await check(record);
        expect(
          (result.verdict, result.reason),
          (Verdict.rejected, VerdictReason.malformed),
        );
      },
    );
  });

  test(
    'big records are checked one at a time, small ones meanwhile',
    () async {
      final big = RecordChecker(
        policy: policy,
        onAppError: (error, _) => appErrors.add(error),
        bigRecord: 400,
      );
      final large = (await seal(changeOf(editAt(1), {}, 300))).bytes;
      final small = (await seal(changeOf(editAt(2), {}))).bytes;
      expect(small.length, lessThan(400));
      expect(large.length, greaterThan(400));
      policy.hold = Completer();
      Future<RecordCheck> checkWith(Uint8List record) =>
          big.check(record, engram: engram, engramLimits: limits);
      final first = checkWith(large);
      final second = checkWith(large);
      final third = checkWith(small);
      await pumpEventQueue();
      // The first and the small one are asking the app; the second waits.
      expect(big.waiting, 2);
      policy.hold!.complete();
      expect((await first).verdict, Verdict.accepted);
      expect((await second).verdict, Verdict.accepted);
      expect((await third).verdict, Verdict.accepted);
      expect(big.waiting, 0);
    },
    timeout: const Timeout(Duration(seconds: 10)),
  );

  test(
    'a big check that fails lets the next one go',
    () async {
      final big = RecordChecker(
        policy: policy,
        onAppError: (error, _) => appErrors.add(error),
        bigRecord: 400,
        limits: const ConnectionLimits(
          handshakeTime: Duration(milliseconds: 100),
        ),
      );
      final large = (await seal(changeOf(editAt(1), {}, 300))).bytes;
      policy.hold = Completer();
      final first = big.check(large, engram: engram, engramLimits: limits);
      await expectLater(first, throwsA(isA<RecordCheckUnanswered>()));
      policy.hold!.complete();
      policy.hold = null;
      final next = await big.check(large, engram: engram, engramLimits: limits);
      expect(next.verdict, Verdict.accepted);
    },
    timeout: const Timeout(Duration(seconds: 10)),
  );

  group('the app', () {
    test(
      'that does not answer in time leaves the record unanswered',
      () async {
        final record = (await seal(changeOf(editAt(1), {}))).bytes;
        policy.hold = Completer();
        final watch = Stopwatch()..start();
        await expectLater(check(record), throwsA(isA<RecordCheckUnanswered>()));
        expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
        expect(checker.waiting, 1);
        policy.hold!.complete();
        await pumpEventQueue();
        expect(checker.waiting, 0);
      },
      timeout: const Timeout(Duration(seconds: 10)),
    );

    test(
      'is asked at most 4 questions at once, given-up ones included',
      () async {
        final record = (await seal(changeOf(editAt(1), {}))).bytes;
        policy.hold = Completer();
        final checks = [for (var i = 0; i < 4; i++) check(record)];
        await pumpEventQueue();
        expect(checker.waiting, 4);
        await expectLater(check(record), throwsA(isA<RecordCheckUnanswered>()));
        for (final waiting in checks) {
          await expectLater(waiting, throwsA(isA<RecordCheckUnanswered>()));
        }
        // Still asked, though given up on: the fifth is refused at once.
        await expectLater(check(record), throwsA(isA<RecordCheckUnanswered>()));
        expect(checker.waiting, 4);
        policy.hold!.complete();
        await pumpEventQueue();
        expect(checker.waiting, 0);
        expect((await check(record)).verdict, Verdict.accepted);
      },
      timeout: const Timeout(Duration(seconds: 10)),
    );

    test('that fails is reported, and the record left unanswered', () async {
      final record = (await seal(changeOf(editAt(1), {}))).bytes;
      policy.fail = StateError('disk full');
      await expectLater(check(record), throwsA(isA<RecordCheckUnanswered>()));
      expect(appErrors.single, isA<StateError>());
      expect(checker.waiting, 0);
    });

    test(
      'that answers about the wrong number of edits is not believed',
      () async {
        final record = (await seal(changeOf(editAt(1), {}))).bytes;
        policy.answerOnly = 0;
        await expectLater(check(record), throwsA(isA<RecordCheckUnanswered>()));
      },
    );
  });

  test(
    'a full-size record is checked within bounds',
    () async {
      // The largest body a 128 KiB note allows: 3 MiB. Measured on golem, in
      // a process of its own: about 0.4 s to seal and 0.33 s to check, with a
      // peak of 15 to 17 MiB above the start, some five copies of the record.
      // A Pi Zero 2 W is perhaps ten times slower. Not asserted: dart test
      // runs every file in one process, so its peak RSS isn't this test's.
      final most = EngramLimits(
        noteLimit: EngramLimits.mostNoteLimit,
        fileCap: 0,
      );
      final payload = most.bodyCap - tagLength - 1 - 1 - 24 - 4;
      final change = changeOf(editAt(1), {}, payload);
      expect(change.toBytes().length + tagLength, most.bodyCap);
      final watch = Stopwatch()..start();
      final sealed = await sealEditRecord(
        engram: engram,
        document: document,
        change: change,
        dependencies: const {},
        key: key,
        signer: writer,
        limits: most,
      );
      final result = await checker.check(
        sealed.bytes,
        engram: engram,
        engramLimits: most,
      );
      expect(result.verdict, Verdict.accepted);
      expect(sealed.bytes.length, lessThanOrEqualTo(most.recordCap));
      expect(watch.elapsed, lessThan(const Duration(seconds: 30)));
      expect(
        await checker
            .check(sealed.bytes, engram: engram, engramLimits: limits)
            .then((r) => r.reason),
        VerdictReason.tooLarge,
      );
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
