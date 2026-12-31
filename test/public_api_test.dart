// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

@Timeout(Duration(seconds: 30))
library;

// What an app can do with the public API alone: this file imports nothing
// else from the package. Two devices, each with a small app holding its
// records and files in memory, connect over loopback and sync.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:brainframe_sync/brainframe_sync.dart';
import 'package:cryptography/cryptography.dart';
import 'package:test/test.dart';

final engram = EnsembleId([7, 7, 7]);
final note = DocumentId.parseUlid('01ARZ3NDEKTSV4RRFFQ69G5FAV');
final limits = EngramLimits(noteLimit: 4096, fileCap: 1 << 20);
final key = EngramKey(KeyId(List.filled(16, 3)), List.filled(32, 4));

/// A record the app has accepted.
typedef Held = ({
  OperationId edit,
  RecordHash hash,
  Uint8List bytes,
  List<Dependency> dependencies,
});

/// One device's app: its writers, keys, accepted records and files, held
/// in memory.
final class App implements RecordPolicy, RecordStore, NoteIndex, FileStore {
  App(this.signers);

  final Map<PeerId, Signer> signers;
  final notes = <DocumentId, Map<OperationId, Held>>{};
  final files = <FileName, Uint8List>{};

  void keep(DocumentId document, Held record) =>
      (notes[document] ??= {})[record.edit] = record;

  Iterable<Held> heldIn(DocumentId document) => notes[document]?.values ?? [];

  // --- RecordPolicy ---

  @override
  Future<Signer?> signerOf(EnsembleId engram, PeerId writer) async =>
      signers[writer];

  @override
  Future<EngramKey?> engramKey(EnsembleId engram, KeyId id) async =>
      id == key.id ? key : null;

  @override
  Future<List<RecordHash?>> held(
    EnsembleId engram,
    DocumentId document,
    List<OperationId> edits,
  ) async => [for (final edit in edits) notes[document]?[edit]?.hash];

  // --- RecordStore ---

  @override
  Stream<List<int>> openRecord(
    EnsembleId engram,
    DocumentId document,
    OperationId edit,
  ) => Stream.value(notes[document]![edit]!.bytes);

  @override
  Future<void> save(
    EnsembleId engram,
    RecordCheck check,
    Uint8List record,
  ) async {
    if (check.verdict != Verdict.accepted) return;
    final header = check.header!;
    keep(header.document, (
      edit: header.edit,
      hash: check.hash!,
      bytes: record,
      dependencies: header.dependencies,
    ));
  }

  // --- NoteIndex ---

  List<({OperationId edit, RecordHash hash})> headsIn(DocumentId document) {
    final builtOn = {
      for (final r in heldIn(document))
        for (final d in r.dependencies) d.edit,
    };
    return [
      for (final r in heldIn(document))
        if (!builtOn.contains(r.edit)) (edit: r.edit, hash: r.hash),
    ];
  }

  @override
  Stream<NoteSummary> summaries(
    EnsembleId engram, {
    int? bucket,
    DocumentId? after,
  }) async* {
    final documents = notes.keys.toList()..sort();
    for (final document in documents) {
      if (bucket != null && bucketOf(document) != bucket) continue;
      if (after != null && document.compareTo(after) <= 0) continue;
      yield NoteSummary(document, NoteSummary.of(headsIn(document)));
    }
  }

  @override
  Future<List<VersionEntry>> versionOf(
    EnsembleId engram,
    DocumentId document,
  ) async {
    final latest = <PeerId, HybridLogicalClock>{};
    for (final r in heldIn(document)) {
      final clock = latest[r.edit.peerId];
      if (clock == null || r.edit.hlc.compareTo(clock) > 0) {
        latest[r.edit.peerId] = r.edit.hlc;
      }
    }
    return [
      for (final MapEntry(:key, :value) in latest.entries)
        (writer: key, clock: value),
    ];
  }

  @override
  Stream<OfferEntry> editsAfter(
    EnsembleId engram,
    DocumentId document,
    List<VersionEntry> vector,
  ) async* {
    final seen = {for (final v in vector) v.writer: v.clock};
    // Oldest first, so each comes after what it builds on.
    final newer = [
      for (final r in heldIn(document))
        if (seen[r.edit.peerId] case final clock?
            when r.edit.hlc.compareTo(clock) <= 0)
          null
        else
          r,
    ].nonNulls.toList()..sort((a, b) => a.edit.hlc.compareTo(b.edit.hlc));
    for (final r in newer) {
      yield (edit: r.edit, hash: r.hash, length: r.bytes.length);
    }
  }

  @override
  Stream<({OperationId edit, RecordHash hash})> headsOf(
    EnsembleId engram,
    DocumentId document,
  ) => Stream.fromIterable(headsIn(document));

  @override
  Future<List<List<Dependency>?>> dependenciesOf(
    EnsembleId engram,
    DocumentId document,
    List<OperationId> edits,
  ) async => [for (final e in edits) notes[document]?[e]?.dependencies];

  @override
  Future<List<OfferEntry?>> entriesOf(
    EnsembleId engram,
    DocumentId document,
    List<OperationId> edits,
  ) async => [
    for (final e in edits)
      if (notes[document]?[e] case final r?)
        (edit: r.edit, hash: r.hash, length: r.bytes.length)
      else
        null,
  ];

  // --- FileStore ---

  @override
  Future<int?> fileSize(EnsembleId engram, KeyId key, FileName name) async =>
      files[name]?.length;

  @override
  Stream<List<int>> openFile(
    EnsembleId engram,
    KeyId key,
    FileName name,
    int offset,
  ) => Stream.value(Uint8List.sublistView(files[name]!, offset));
}

/// Where a file fetched goes, in memory.
final class Arrival implements FileTarget {
  final arrived = BytesBuilder();

  @override
  int get held => arrived.length;

  @override
  Stream<List<int>> readHeld(int length) =>
      Stream.value(Uint8List.sublistView(arrived.toBytes(), 0, length));

  @override
  Future<FileSink> openAt(int keep) async => _Sink(arrived);
}

final class _Sink implements FileSink {
  _Sink(this._bytes);

  final BytesBuilder _bytes;

  @override
  Future<void> add(Uint8List bytes) async => _bytes.add(bytes);

  @override
  Future<void> close() async {}
}

/// Every device of the engram is a member.
final class _Members implements ConnectionPolicy {
  _Members(this.keys);

  final Set<ConnectionKey> keys;

  @override
  Future<Standing> standingOf(EnsembleId ensemble, ConnectionKey key) async =>
      ensemble == engram && keys.contains(key)
      ? Standing.member
      : Standing.stranger;

  @override
  Stream<ConnectionKey> membersOf(EnsembleId ensemble) =>
      Stream.fromIterable(ensemble == engram ? keys : const []);
}

void main() {
  late SigningKeyPair writing;
  late PeerId writer;
  late Map<PeerId, Signer> signers;
  final started = <SyncPeer>[];

  setUp(() async {
    writing = await SigningKeyPair.generate();
    writer = PeerId.parse('6f1c2a7e-3b5d-4e8f-9a01-23456789abcd');
    signers = {
      writer: (key: writing.publicKey, standing: WriterStanding.writer),
    };
  });

  tearDown(() async {
    for (final peer in started) {
      await peer.close();
    }
    started.clear();
  });

  Future<Held> write(App app, int l, List<Held> on) async {
    final edit = OperationId(writer, HybridLogicalClock(l: l, c: 0));
    final sealed = await sealEditRecord(
      engram: engram,
      document: note,
      change: Change.fromPayloadBytes(
        id: edit,
        deps: {for (final d in on) d.edit},
        author: writer,
        payloadBytes: Uint8List(8),
      ),
      dependencies: {for (final d in on) d.edit: d.hash},
      key: key,
      signer: writing,
      limits: limits,
    );
    final record = (
      edit: edit,
      hash: sealed.hash,
      bytes: sealed.bytes,
      dependencies: [for (final d in on) (edit: d.edit, hash: d.hash)],
    );
    app.keep(note, record);
    return record;
  }

  /// Two devices with these apps, connected, each running a session.
  Future<(RecordSession, RecordSession)> connect(App a, App b) async {
    final network = InMemoryNetwork();
    final loopback = InternetAddress.loopbackIPv4;
    final keys = [
      await ConnectionKeyPair.generate(),
      await ConnectionKeyPair.generate(),
    ];
    final members = _Members({for (final k in keys) k.publicKey});
    final budget = RecordBudget();
    final sessions = [Completer<RecordSession>(), Completer<RecordSession>()];
    for (final (i, app) in [a, b].indexed) {
      started.add(
        await SyncPeer.start(
          engrams: () => [(ensemble: engram, key: keys[i])],
          policy: members,
          discovery: network.device(loopback),
          address: loopback,
          onAppError: Error.throwWithStackTrace,
          onConnection: (connection) {
            if (sessions[i].isCompleted) return;
            sessions[i].complete(
              RecordSession.over(
                connection,
                engramLimits: limits,
                checker: RecordChecker(
                  policy: app,
                  onAppError: Error.throwWithStackTrace,
                ),
                store: app,
                budget: budget,
                onAppError: Error.throwWithStackTrace,
                notes: app,
                files: app,
              ),
            );
          },
        ),
      );
    }
    return (await sessions[0].future, await sessions[1].future);
  }

  test('a note only one side holds is caught up on connecting', () async {
    final a = App(signers);
    final b = App(signers);
    final first = await write(a, 1, []);
    final second = await write(a, 2, [first]);
    final (_, sb) = await connect(a, b);
    final result = await sb.caughtUp!;
    expect(result.complete, isTrue);
    expect(b.heldIn(note).map((r) => r.edit).toSet(), {
      first.edit,
      second.edit,
    });
    expect(b.notes[note]![second.edit]!.bytes, second.bytes);
  });

  test('a record offered is checked and saved', () async {
    final a = App(signers);
    final b = App(signers);
    final (sa, sb) = await connect(a, b);
    await sa.caughtUp;
    await sb.caughtUp;
    final record = await write(a, 5, []);
    final answers = await sa.offer(note, [
      (edit: record.edit, hash: record.hash, length: record.bytes.length),
    ]);
    expect(answers, [const Stored(Verdict.accepted, VerdictReason.checksOut)]);
    expect(b.notes[note]![record.edit]!.hash, record.hash);
  });

  test('a file is fetched and checked', () async {
    final a = App(signers);
    final b = App(signers);
    final bytes = Uint8List.fromList(List.generate(150000, (i) => i * 7));
    final sha = (await Sha256().hash(bytes)).bytes;
    a.files[await fileName(key, sha)] = bytes;
    final (_, sb) = await connect(a, b);
    final arrival = Arrival();
    final result = await sb.fetchFile((
      key: key.id,
      sha256: sha,
      size: bytes.length,
    ), arrival);
    expect(result, (outcome: FileOutcome.arrived, kept: bytes.length));
    expect(arrival.arrived.toBytes(), bytes);
  });
}
