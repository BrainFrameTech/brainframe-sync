// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:brainframe_sync/src/connection/ensemble_id.dart';
import 'package:brainframe_sync/src/connection/limits.dart';
import 'package:brainframe_sync/src/crdt_types.dart';
import 'package:brainframe_sync/src/records/catch_up.dart';
import 'package:brainframe_sync/src/records/document_id.dart';
import 'package:brainframe_sync/src/records/engram_limits.dart';
import 'package:brainframe_sync/src/records/record_budget.dart';
import 'package:brainframe_sync/src/records/record_check.dart';
import 'package:brainframe_sync/src/records/record_format.dart';
import 'package:brainframe_sync/src/records/record_keys.dart';
import 'package:brainframe_sync/src/records/record_seal.dart';
import 'package:brainframe_sync/src/records/record_session.dart';
import 'package:brainframe_sync/src/records/record_transport.dart';
import 'package:test/test.dart';

import 'channels.dart';
import 'fixtures.dart';

late SigningKeyPair signer;
late EngramKey key;

final sizes = EngramLimits(noteLimit: 4096, fileCap: 1 << 20);

/// A record the app holds, accepted.
typedef Held = ({
  OperationId edit,
  RecordHash hash,
  Set<OperationId> deps,
  Uint8List bytes,
});

/// One device's app: its records, and what it knows of its notes.
final class Notes implements RecordStore, NoteIndex {
  Notes(this.policy);

  final FakePolicy policy;

  /// Each note's accepted records, in dependency order.
  final notes = <DocumentId, List<Held>>{};

  /// Records saved not accepted, which no answer counts.
  final unaccepted = <RecordCheck>[];

  /// Each question asked, by name.
  final asked = <String>[];

  /// Set to break or slow one kind of question.
  Object? failSummaries;
  var reverse = false;

  /// While set, saves wait for it.
  Completer<void>? holdSaves;

  /// The note whose saves [holdSaves] holds, or null for every note.
  DocumentId? holdOnly;

  /// How many saves began.
  var saveCalls = 0;
  Object? failEditsAfter;
  Object? failHeads;
  var endlessHeads = false;
  var headsRead = 0;
  List<OfferEntry?>? entriesOverride;
  Object? failEntries;
  List<({OperationId edit, RecordHash hash})>? headsOverride;
  List<List<Dependency>?> Function(List<OperationId> edits)?
  dependenciesOverride;

  /// Fails every listing of one bucket, but not the first summing up.
  var failListing = false;
  var hangEditsAfter = false;
  List<VersionEntry>? versionOverride;
  Object? failVersion;
  int? lengthOverride;

  /// Keeps [held] as an accepted record of [document].
  void keep(DocumentId document, Held held) {
    (notes[document] ??= []).add(held);
    policy.records[held.edit] = held.hash;
  }

  /// Takes every record of [other], as a device in step would.
  void copyFrom(Notes other) {
    for (final MapEntry(key: document, value: records) in other.notes.entries) {
      for (final held in records) {
        keep(document, held);
      }
    }
  }

  Iterable<({OperationId edit, RecordHash hash})> headsIn(List<Held> held) {
    final built = {for (final h in held) ...h.deps};
    return [
      for (final h in held)
        if (!built.contains(h.edit)) (edit: h.edit, hash: h.hash),
    ];
  }

  @override
  Stream<NoteSummary> summaries(
    EnsembleId engram, {
    int? bucket,
    DocumentId? after,
  }) async* {
    asked.add('summaries');
    if (failSummaries case final error?) throw error;
    if (failListing && bucket != null) throw StateError('disk');
    final documents = notes.keys.toList()
      ..sort((a, b) => compareBytes(a.bytes, b.bytes) * (reverse ? -1 : 1));
    for (final document in documents) {
      if (bucket != null && bucketOf(document) != bucket) continue;
      if (after != null && compareBytes(after.bytes, document.bytes) >= 0) {
        continue;
      }
      yield NoteSummary(document, NoteSummary.of(headsIn(notes[document]!)));
    }
  }

  @override
  Future<List<VersionEntry>> versionOf(
    EnsembleId engram,
    DocumentId document,
  ) async {
    asked.add('versionOf');
    if (failVersion case final error?) throw error;
    if (versionOverride case final vector?) return vector;
    final latest = <PeerId, HybridLogicalClock>{};
    for (final held in notes[document] ?? const <Held>[]) {
      final seen = latest[held.edit.peerId];
      if (seen == null || seen.compareTo(held.edit.hlc) < 0) {
        latest[held.edit.peerId] = held.edit.hlc;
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
    asked.add('editsAfter');
    if (failEditsAfter case final error?) throw error;
    if (hangEditsAfter) {
      await Completer<void>().future;
    }
    final clocks = {for (final v in vector) v.writer: v.clock};
    for (final held in notes[document] ?? const <Held>[]) {
      final clock = clocks[held.edit.peerId];
      if (clock == null || clock.compareTo(held.edit.hlc) < 0) {
        yield (
          edit: held.edit,
          hash: held.hash,
          length: lengthOverride ?? held.bytes.length,
        );
      }
    }
  }

  @override
  Stream<({OperationId edit, RecordHash hash})> headsOf(
    EnsembleId engram,
    DocumentId document,
  ) async* {
    asked.add('headsOf');
    if (failHeads case final error?) throw error;
    if (endlessHeads) {
      // Far more than any reader may take, but not so many that one without
      // a cap fills the memory.
      for (var i = 0; i < 10000; i++) {
        headsRead++;
        yield (edit: editAt(i + 1), hash: RecordHash(List.filled(32, 1)));
      }
      return;
    }
    if (headsOverride case final heads?) {
      yield* Stream.fromIterable(heads);
      return;
    }
    yield* Stream.fromIterable(headsIn(notes[document] ?? const []));
  }

  @override
  Future<List<List<Dependency>?>> dependenciesOf(
    EnsembleId engram,
    DocumentId document,
    List<OperationId> edits,
  ) async {
    asked.add('dependenciesOf');
    if (dependenciesOverride case final answer?) return answer(edits);
    final held = {for (final h in notes[document] ?? const <Held>[]) h.edit: h};
    return [
      for (final edit in edits)
        if (held[edit] case final h?)
          [for (final d in h.deps) (edit: d, hash: held[d]!.hash)]
        else
          null,
    ];
  }

  @override
  Future<List<OfferEntry?>> entriesOf(
    EnsembleId engram,
    DocumentId document,
    List<OperationId> edits,
  ) async {
    asked.add('entriesOf');
    if (failEntries case final error?) throw error;
    if (entriesOverride case final entries?) return entries;
    final held = {for (final h in notes[document] ?? const <Held>[]) h.edit: h};
    return [
      for (final edit in edits)
        if (held[edit] case final h?)
          (edit: h.edit, hash: h.hash, length: lengthOverride ?? h.bytes.length)
        else
          null,
    ];
  }

  @override
  Stream<List<int>> openRecord(
    EnsembleId engram,
    DocumentId document,
    OperationId edit,
  ) => Stream.value(
    notes[document]!.firstWhere((held) => held.edit == edit).bytes,
  );

  @override
  Future<void> save(
    EnsembleId engram,
    RecordCheck check,
    Uint8List record,
  ) async {
    saveCalls++;
    final header = check.header!;
    if (holdOnly == null || header.document == holdOnly) {
      await holdSaves?.future;
    }
    if (check.verdict != Verdict.accepted) {
      unaccepted.add(check);
      return;
    }
    keep(header.document, (
      edit: header.edit,
      hash: check.hash!,
      deps: {for (final d in header.dependencies) d.edit},
      bytes: record,
    ));
  }
}

/// A device: its app, and a session over [channel].
final class Node {
  Node(
    this.channel, {
    this.mayExchange,
    this.limits = const RecordLimits(),
    this.withIndex = true,
  }) {
    policy
      ..signers[writerId] = (
        key: signer.publicKey,
        standing: WriterStanding.writer,
      )
      ..keys[key.id] = key;
  }

  final bool Function()? mayExchange;
  final RecordLimits limits;
  final bool withIndex;

  /// Starts on first use, so a test can write its notes first.
  late final session = RecordSession(
    channel: channel,
    engram: engram,
    peer: Object(),
    engramLimits: sizes,
    checker: RecordChecker(
      policy: policy,
      onAppError: (error, _) => errors.add(error),
      limits: const ConnectionLimits(),
    ),
    store: app,
    budget: RecordBudget(),
    onAppError: (error, _) => errors.add(error),
    limits: limits,
    mayExchange: mayExchange,
    notes: withIndex ? app : null,
    onOtherVersion: others.add,
  );

  /// The other versions of edits it heard of.
  final others = <OtherVersion>[];

  final MemoryChannel channel;
  final policy = FakePolicy();
  late final app = Notes(policy);
  final errors = <Object>[];

  /// Seals an edit to [note] at clock [l], on top of [on], and keeps it.
  Future<Held> write(DocumentId note, int l, {List<Held> on = const []}) async {
    final change = changeOf(editAt(l), {for (final h in on) h.edit});
    final sealed = await sealEditRecord(
      engram: engram,
      document: note,
      change: change,
      dependencies: {for (final h in on) h.edit: h.hash},
      key: key,
      signer: signer,
      limits: sizes,
    );
    final held = (
      edit: change.id,
      hash: sealed.hash,
      deps: {for (final h in on) h.edit},
      bytes: sealed.bytes,
    );
    app.keep(note, held);
    return held;
  }

  /// Writes a chain of [count] edits to [note], from clock [from].
  Future<void> chain(DocumentId note, int from, int count) async {
    var last = <Held>[];
    for (var i = 0; i < count; i++) {
      last = [await write(note, from + i, on: last)];
    }
  }
}

/// Starts both sessions, and waits for each to catch up.
Future<(CatchUpResult, CatchUpResult)> both(Node a, Node b) async {
  final ra = a.session.caughtUp!;
  final rb = b.session.caughtUp!;
  return (await ra, await rb);
}

(Node, Node) nodes({bool Function()? bMay}) {
  final (ca, cb) = MemoryChannel.pair();
  return (Node(ca), Node(cb, mayExchange: bMay));
}

/// The [index]th of a run of notes, as ULIDs would be: in order.
DocumentId noteAt(int index, [int seed = 0]) {
  final bytes = Uint8List(16)
    ..[0] = seed
    ..[13] = index >> 16
    ..[14] = index >> 8
    ..[15] = index & 0xff;
  return DocumentId(bytes);
}

/// [count] notes that all fall in [bucket], in order.
List<DocumentId> notesIn(int bucket, int count) {
  final found = <DocumentId>[];
  for (var i = 0; found.length < count; i++) {
    if (bucketOf(noteAt(i, 9)) == bucket) found.add(noteAt(i, 9));
  }
  return found;
}

Set<OperationId> heldBy(Node node) => {
  for (final records in node.app.notes.values)
    for (final held in records) held.edit,
};

const short = Timeout(Duration(seconds: 20));

/// A session with a note index at one end, and a test speaking by hand at
/// the other.
final class Raw {
  Raw({bool Function()? mayExchange, Duration? appTime}) {
    final (ours, theirs) = MemoryChannel.pair();
    raw = ours;
    node = Node(
      theirs,
      mayExchange: mayExchange,
      limits: RecordLimits(appTime: appTime ?? const Duration(seconds: 10)),
    );
  }

  late final MemoryChannel raw;
  late final Node node;

  Future<void> hello() {
    node.session;
    return raw.send(helloOf(sizes));
  }

  Future<Uint8List> nextOf(int type) async {
    while (true) {
      final message = await raw.receive();
      if (message == null) throw StateError('closed');
      if (message[0] == type) return message;
    }
  }

  /// Sends hello and buckets, all differing from any device's.
  Future<void> open() async {
    await hello();
    await raw.send(bucketsOf(List.filled(256 * 32, 0xee)));
  }
}

Uint8List helloOf(EngramLimits sizes) {
  final hello = ByteData(14)
    ..setUint8(0, TransportType.hello)
    ..setUint8(1, 0)
    ..setUint32(2, sizes.noteLimit);
  setUint64(hello, 6, sizes.fileCap);
  return hello.buffer.asUint8List();
}

Uint8List bucketsOf(List<int> hashes) =>
    Uint8List.fromList([TransportType.buckets, ...hashes]);

Uint8List notesWanted(int bucket, [DocumentId? after]) {
  final message = Uint8List(19)
    ..[0] = TransportType.notesWanted
    ..[1] = bucket
    ..[2] = after == null ? 0 : 1;
  if (after != null) message.setAll(3, after.bytes);
  return message;
}

Uint8List notesPage(
  int bucket,
  List<NoteSummary> notes, {
  bool more = false,
  int? count,
}) {
  final out = BytesBuilder()
    ..addByte(TransportType.notes)
    ..addByte(bucket)
    ..addByte(more ? 1 : 0)
    ..add(
      (ByteData(2)..setUint16(0, count ?? notes.length)).buffer.asUint8List(),
    );
  for (final note in notes) {
    out
      ..add(note.document.bytes)
      ..add(note.heads);
  }
  return out.toBytes();
}

Uint8List vectorMessage(
  DocumentId note,
  List<VersionEntry> vector, {
  int? count,
}) {
  final out = BytesBuilder()
    ..addByte(TransportType.vector)
    ..add(note.bytes)
    ..add(
      (ByteData(2)..setUint16(0, count ?? vector.length)).buffer.asUint8List(),
    );
  for (final entry in vector) {
    out
      ..add(entry.writer.toUint8List())
      ..add(entry.clock.toUint8List());
  }
  return out.toBytes();
}

Uint8List headsMessage(
  DocumentId note,
  List<({OperationId edit, RecordHash hash})> heads, {
  bool tooMany = false,
  int? count,
}) {
  final out = BytesBuilder()
    ..addByte(TransportType.heads)
    ..add(note.bytes)
    ..addByte(tooMany ? 1 : 0)
    ..add(
      (ByteData(2)..setUint16(0, count ?? heads.length)).buffer.asUint8List(),
    );
  for (final head in heads) {
    out
      ..add(head.edit.toUint8List())
      ..add(head.hash.bytes);
  }
  return out.toBytes();
}

/// An answer about [edits]: each held with [deps], or not held if null.
Uint8List dependenciesMessage(
  DocumentId note,
  List<(OperationId, List<Dependency>?)> edits, {
  int? count,
}) {
  final out = BytesBuilder()
    ..addByte(TransportType.dependencies)
    ..add(note.bytes)
    ..add(
      (ByteData(2)..setUint16(0, count ?? edits.length)).buffer.asUint8List(),
    );
  for (final (edit, deps) in edits) {
    out
      ..add(edit.toUint8List())
      ..addByte(deps == null ? 0 : 1)
      ..addByte(deps?.length ?? 0);
    for (final d in deps ?? const <Dependency>[]) {
      out
        ..add(d.edit.toUint8List())
        ..add(d.hash.bytes);
    }
  }
  return out.toBytes();
}

Uint8List namingEdits(int type, DocumentId note, List<OperationId> edits) {
  final out = BytesBuilder()
    ..addByte(type)
    ..add(note.bytes)
    ..addByte(edits.length);
  for (final edit in edits) {
    out.add(edit.toUint8List());
  }
  return out.toBytes();
}

NoteSummary summaryOf(DocumentId note, [int fill = 1]) =>
    NoteSummary(note, List.filled(32, fill));

/// A session that pulls a note from a test speaking by hand, through to
/// its ask for the note's heads.
Future<(Raw, DocumentId)> toHeads() async {
  final by = Raw();
  final note = notesIn(0, 1).single;
  await by.open();
  await by.nextOf(TransportType.notesWanted);
  await by.raw.send(notesPage(0, [summaryOf(note)]));
  await by.nextOf(TransportType.vector);
  await by.raw.send(
    Uint8List(17)
      ..[0] = TransportType.caughtUp
      ..setAll(1, note.bytes),
  );
  final ask = await by.nextOf(TransportType.headsWanted);
  expect(DocumentId(ask.sublist(1)), note);
  return (by, note);
}

void main() {
  setUpAll(() async {
    signer = await SigningKeyPair.fromSeed(List.generate(32, (i) => i));
    key = EngramKey(KeyId(List.filled(16, 7)), List.generate(32, (i) => i));
  });

  group('what every peer computes', () {
    test('a note\'s summary is the same whatever order its heads come in', () {
      final one = (edit: editAt(1), hash: RecordHash(List.filled(32, 1)));
      final two = (edit: editAt(2), hash: RecordHash(List.filled(32, 2)));
      expect(NoteSummary.of([one, two]), NoteSummary.of([two, one]));
      expect(NoteSummary.of([one]), isNot(NoteSummary.of([two])));
      expect(() => NoteSummary.of(const []), throwsArgumentError);
    });

    test('summaries and buckets are pinned', () {
      // Any change here is a new wire version.
      expect(
        toHex(
          NoteSummary.of([
            (edit: editAt(1), hash: RecordHash(List.filled(32, 1))),
          ]),
        ),
        pinnedSummary,
      );
      expect(bucketOf(document), pinnedBucket);
    });

    test('notes spread across the buckets, though their IDs share a start', () {
      final buckets = {for (var i = 0; i < 2000; i++) bucketOf(noteAt(i))};
      expect(buckets.length, greaterThan(240));
    });

    test('a summary must be 32 bytes', () {
      expect(() => NoteSummary(document, [1]), throwsArgumentError);
    });
  });

  group('catching up', () {
    test('a device takes every note it lacks, and gives what it has', () async {
      final (a, b) = nodes();
      for (var n = 0; n < 5; n++) {
        await a.chain(noteAt(n), 100 * n + 1, 3);
      }
      await b.chain(noteAt(50), 9001, 2);
      final [ra, rb] = await Future.wait([
        a.session.caughtUp!,
        b.session.caughtUp!,
      ]);
      expect(ra.complete, isTrue);
      expect(rb.complete, isTrue);
      expect(rb.notesAsked, 5);
      expect(ra.notesAsked, 1);
      expect(heldBy(b), heldBy(a));
      expect(heldBy(a).length, 17);
      expect(a.errors, isEmpty);
      expect(b.errors, isEmpty);
      expect(a.session.isEnded, isFalse);
    }, timeout: short);

    test(
      'a note both hold, one further on, sends only what is newer',
      () async {
        final (a, b) = nodes();
        await a.chain(noteAt(1), 1, 6);
        final earlier = a.app.notes[noteAt(1)]!.take(4);
        for (final held in earlier) {
          b.app.keep(noteAt(1), held);
        }
        final (_, rb) = await both(a, b);
        expect(rb.notesAsked, 1);
        expect(heldBy(b), heldBy(a));
        // Only the two newer were offered: the four held cost nothing.
        final offers = a.channel.sent.where((m) => m[0] == TransportType.offer);
        expect(offers.single[17], 2);
      },
      timeout: short,
    );

    test('two devices in step exchange only their buckets', () async {
      final (a, b) = nodes();
      for (var n = 0; n < 20; n++) {
        await a.chain(noteAt(n), 10 * n + 1, 2);
      }
      b.app.copyFrom(a.app);
      final [ra, rb] = await Future.wait([
        a.session.caughtUp!,
        b.session.caughtUp!,
      ]);
      expect((ra.bucketsDiffering, rb.bucketsDiffering), (0, 0));
      expect((ra.notesAsked, rb.notesAsked), (0, 0));
      expect(a.channel.sent.map((m) => m[0]), [
        TransportType.hello,
        TransportType.buckets,
      ]);
      expect(a.channel.bytesSent, 14 + 1 + 8192);
    }, timeout: short);

    test(
      'a bucket of more than a page is read a page at a time',
      () async {
        final (a, b) = nodes();
        final crowded = notesIn(0, maxNotesPerPage + 40);
        for (var i = 0; i < crowded.length; i++) {
          await a.write(crowded[i], i + 1);
        }
        b.app.copyFrom(a.app);
        // One note further on, the last in the bucket.
        await a.write(crowded.last, 5000, on: a.app.notes[crowded.last]!);
        final (_, rb) = await both(a, b);
        expect(rb, (
          bucketsDiffering: 1,
          notesAsked: 1,
          notesWalked: 0,
          complete: true,
        ));
        expect(heldBy(b), heldBy(a));
        final pages = a.channel.sent.where((m) => m[0] == TransportType.notes);
        expect(pages.map((m) => (m[2], ByteData.sublistView(m).getUint16(3))), [
          (1, maxNotesPerPage),
          (0, 40),
        ]);
      },
      timeout: const Timeout(Duration(seconds: 60)),
    );

    test(
      'a first sync over every bucket queues no more than it may',
      () async {
        // Every bucket differs, so each side pulls 256 of them: one at a
        // time, or the replies would pass maxQueued.
        final (a, b) = nodes();
        for (var n = 0; n < 1200; n++) {
          await a.write(noteAt(n), n + 1);
        }
        final (_, rb) = await both(a, b);
        expect(rb.complete, isTrue);
        expect(rb.bucketsDiffering, greaterThan(250));
        expect(heldBy(b).length, 1200);
        expect(b.session.isEnded, isFalse);
      },
      timeout: const Timeout(Duration(seconds: 120)),
    );

    test('a note that can\'t be brought in step is tried once', () async {
      final (a, b) = nodes();
      await a.chain(noteAt(1), 1, 2);
      // b doesn't know the writer, so refuses both records.
      b.policy.signers.clear();
      final (_, rb) = await both(a, b);
      expect(rb, (
        bucketsDiffering: 1,
        notesAsked: 1,
        notesWalked: 1,
        complete: true,
      ));
      expect(heldBy(b), isEmpty);
      await pumpEventQueue(times: 200);
      expect(
        b.channel.sent.where((m) => m[0] == TransportType.headsWanted),
        hasLength(1),
      );
      expect(
        b.channel.sent.where((m) => m[0] == TransportType.vector).length,
        1,
      );
    }, timeout: short);

    test('records not accepted move no summary on', () async {
      final (a, b) = nodes();
      final first = await a.write(noteAt(1), 1);
      // Its dependency is missing, so b holds it as pending.
      await a.write(noteAt(1), 2, on: [first]);
      a.app.notes[noteAt(1)]!.removeAt(0);
      a.policy.records.remove(first.edit);
      final (_, rb) = await both(a, b);
      expect(rb.complete, isTrue);
      expect(b.app.unaccepted.single.verdict, Verdict.pending);
      expect(b.app.notes, isEmpty);
    }, timeout: short);

    test('a version vector names at most 2,048 writers, the latest', () async {
      final by = Raw();
      final note = notesIn(3, 1).single;
      by.node.app.versionOverride = [
        for (var i = 0; i < maxVectorWriters + 100; i++)
          (
            writer: PeerId.parse(
              '00000000-0000-4000-8000-${i.toRadixString(16).padLeft(12, '0')}',
            ),
            clock: HybridLogicalClock(l: i + 1, c: 0),
          ),
      ];
      await by.open();
      final ask = await by.nextOf(TransportType.notesWanted);
      final bucket = ask[1];
      expect(bucket, 0);
      // Empty pages until bucket 3.
      for (var b = 0; b < 3; b++) {
        await by.raw.send(notesPage(b, const []));
        await by.nextOf(TransportType.notesWanted);
      }
      await by.raw.send(notesPage(3, [summaryOf(note)]));
      final vector = await by.nextOf(TransportType.vector);
      final count = ByteData.sublistView(vector).getUint16(17);
      expect(count, maxVectorWriters);
      expect(vector.length, 19 + count * 24);
      final clocks = [
        for (var i = 0; i < count; i++)
          HybridLogicalClock.fromUint8List(vector, offset: 35 + i * 24).l,
      ];
      expect(clocks.reduce(min), 101);
    }, timeout: short);
  });

  group('more than an offer holds', () {
    test(
      'a note far behind takes several offers, in order',
      () async {
        final (a, b) = nodes();
        await a.chain(noteAt(1), 1, 150);
        final (_, rb) = await both(a, b);
        expect(rb.complete, isTrue);
        expect(heldBy(b).length, 150);
        expect(b.app.unaccepted, isEmpty);
        final offers = a.channel.sent.where((m) => m[0] == TransportType.offer);
        expect(offers.map((m) => m[17]), [64, 64, 22]);
        // And not by way of offers that failed.
        expect(a.errors, isEmpty);
      },
      timeout: const Timeout(Duration(seconds: 60)),
    );

    test(
      'an offer of the app\'s own waits its turn',
      () async {
        final (a, b) = nodes();
        await a.chain(noteAt(1), 1, 100);
        final own = await a.write(noteAt(2), 500);
        b.session;
        final offered = a.session.offer(noteAt(2), [
          (edit: own.edit, hash: own.hash, length: own.bytes.length),
        ]);
        final (_, rb) = await both(a, b);
        expect(rb.complete, isTrue);
        expect(await offered, hasLength(1));
        expect(heldBy(b), heldBy(a));
      },
      timeout: const Timeout(Duration(seconds: 60)),
    );
  });

  test('an empty bucket\'s hash is 32 zero bytes', () async {
    final by = Raw();
    await by.hello();
    final buckets = await by.nextOf(TransportType.buckets);
    expect(buckets.length, 1 + 8192);
    expect(buckets.skip(1).every((b) => b == 0), isTrue);
  }, timeout: short);

  group('offers taking turns', () {
    test('the app\'s offer waits while catching up offers', () async {
      final (a, b) = nodes();
      await a.chain(noteAt(1), 1, 3);
      final own = await a.write(noteAt(2), 500);
      b.app.holdSaves = Completer();
      final (ra, rb) = (a.session.caughtUp!, b.session.caughtUp!);
      // Catching up holds the offer once b's first save waits.
      while (!a.channel.sent.any((m) => m[0] == TransportType.piece)) {
        await pumpEventQueue();
      }
      final offered = a.session.offer(noteAt(2), [
        (edit: own.edit, hash: own.hash, length: own.bytes.length),
      ]);
      b.app.holdSaves!.complete();
      expect(await offered, [
        const Stored(Verdict.accepted, VerdictReason.checksOut),
      ]);
      expect((await rb).complete, isTrue);
      await ra;
      expect(heldBy(b), heldBy(a));
    }, timeout: short);

    test(
      'catching up offers even with the app\'s offers all waiting',
      () async {
        final (a, b) = nodes();
        await a.chain(noteAt(1), 1, 3);
        final own = await a.write(noteAt(3), 500);
        final hold = b.app.holdSaves = Completer();
        b.app.holdOnly = noteAt(3);
        Future<List<RecordAnswer>> offerOwn() => a.session.offer(noteAt(3), [
          (edit: own.edit, hash: own.hash, length: own.bytes.length),
        ]);
        // One offer held in b's save, and every place behind it taken, before
        // catching up offers anything.
        final offered = [offerOwn()];
        await pumpEventQueue(times: 1);
        for (var i = 0; i < maxOffersWaiting; i++) {
          offered.add(offerOwn());
        }
        final (ra, rb) = (a.session.caughtUp!, b.session.caughtUp!);
        while (b.app.saveCalls == 0) {
          await pumpEventQueue();
        }
        hold.complete();
        await Future.wait(offered);
        expect((await rb).complete, isTrue);
        await ra;
        expect(heldBy(b), heldBy(a));
        expect(a.errors, isEmpty);
      },
      timeout: short,
    );

    test('records all refused before still end with caught up', () async {
      final (a, b) = nodes();
      final one = await a.write(noteAt(1), 1);
      // b refuses it once; catching up then finds it refused before.
      b.policy.signers.clear();
      b.session;
      final first = await a.session.offer(noteAt(1), [
        (edit: one.edit, hash: one.hash, length: one.bytes.length),
      ]);
      expect(first.single, isA<Refused>());
      final (_, rb) = await both(a, b);
      expect(rb, (
        bucketsDiffering: 1,
        notesAsked: 1,
        notesWalked: 1,
        complete: true,
      ));
      expect(
        a.channel.sent.where((m) => m[0] == TransportType.offer),
        hasLength(1),
      );
    }, timeout: short);

    test(
      'an app that fails to list edits is heard of, and walked past',
      () async {
        final (a, b) = nodes();
        await a.chain(noteAt(1), 1, 1);
        a.app.failEditsAfter = StateError('disk');
        final (_, rb) = await both(a, b);
        expect(rb.complete, isTrue);
        expect(rb.notesWalked, 1);
        expect(a.errors.single, isA<StateError>());
        // The walk back from the heads found it all the same.
        expect(heldBy(b), heldBy(a));
      },
      timeout: short,
    );
  });

  group('walking back from the heads', () {
    test(
      'a device restored from an old backup gets the edits it lost',
      () async {
        // b kept edits 1 and 2, then made 6: its vector counts the writer up
        // to 6, so a's 3 to 5 are never offered for it.
        final (a, b) = nodes();
        await a.chain(noteAt(1), 1, 5);
        final early = a.app.notes[noteAt(1)]!;
        b.app
          ..keep(noteAt(1), early[0])
          ..keep(noteAt(1), early[1]);
        await b.write(noteAt(1), 6, on: [early[1]]);
        final (ra, rb) = await both(a, b);
        expect(rb.complete, isTrue);
        expect(rb.notesWalked, 1);
        expect(heldBy(b), heldBy(a));
        expect(heldBy(b).length, 6);
        expect(b.app.unaccepted, isEmpty);
        // Only the three it lacked are asked for, not those it accepted.
        final asks = b.channel.sent.where(
          (m) => m[0] == TransportType.offerThese,
        );
        expect(asks.single[17], 3);
        expect(ra.complete, isTrue);
      },
      timeout: short,
    );

    test('edits come in dependency order, however they were reached', () async {
      // h builds on m and x; m on y; y on x: x is found first, but must
      // come before y.
      final (a, b) = nodes();
      final root = await a.write(noteAt(1), 1);
      final x = await a.write(noteAt(1), 2, on: [root]);
      final y = await a.write(noteAt(1), 3, on: [x]);
      final m = await a.write(noteAt(1), 4, on: [y]);
      await a.write(noteAt(1), 5, on: [m, x]);
      b.app.keep(noteAt(1), root);
      await b.write(noteAt(1), 100, on: [root]);
      final (_, rb) = await both(a, b);
      expect(rb.notesWalked, 1);
      expect(b.app.unaccepted, isEmpty);
      // One ask: the answer follows on down to what b holds, and names x,
      // reached twice, once.
      final asked = [
        for (final m in b.channel.sent)
          if (m[0] == TransportType.dependenciesWanted)
            for (var i = 0; i < m[17]; i++)
              OperationId.fromUint8List(m, offset: 18 + i * 24),
      ];
      expect(asked, hasLength(1));
      final answer = a.channel.sent.singleWhere(
        (m) => m[0] == TransportType.dependencies,
      );
      expect(ByteData.sublistView(answer).getUint16(17), 5);
      expect(heldBy(b), heldBy(a));
    }, timeout: short);

    test('an edit held pending is walked through, not stopped at', () async {
      // b kept 1 and 2, made 6, and holds 4 and 5 pending, waiting on 3: a
      // walk that stopped at what b holds would never find 3.
      final (a, b) = nodes();
      await a.chain(noteAt(1), 1, 5);
      final edits = a.app.notes[noteAt(1)]!;
      b.app
        ..keep(noteAt(1), edits[0])
        ..keep(noteAt(1), edits[1]);
      for (final pending in edits.skip(3)) {
        b.policy.records[pending.edit] = pending.hash;
      }
      await b.write(noteAt(1), 6, on: [edits[1]]);
      final (_, rb) = await both(a, b);
      expect(rb.complete, isTrue);
      expect(rb.notesWalked, 1);
      expect(heldBy(b), contains(edits[2].edit));
    }, timeout: short);

    test(
      'an edit accepted here under another hash is told, not fetched',
      () async {
        final (by, note) = await toHeads();
        final mine = await by.node.write(note, 80);
        final theirs = (edit: mine.edit, hash: RecordHash(List.filled(32, 9)));
        await by.raw.send(headsMessage(note, [theirs]));
        // Nothing missing: on to the next bucket.
        expect((await by.nextOf(TransportType.notesWanted))[1], 1);
        expect(by.node.others.single, (
          document: note,
          edit: mine.edit,
          offered: theirs.hash,
          held: mine.hash,
        ));
      },
      timeout: short,
    );

    test('an edit already found is asked about once', () async {
      // Each answer covers one edit: x is named by h1, then by h2 before x
      // is answered.
      final (by, note) = await toHeads();
      RecordHash hash(int i) => RecordHash(List.filled(32, i));
      final h1 = (edit: editAt(301), hash: hash(1));
      final h2 = (edit: editAt(302), hash: hash(2));
      final x = (edit: editAt(300), hash: hash(3));
      await by.raw.send(headsMessage(note, [h1, h2]));
      await by.nextOf(TransportType.dependenciesWanted);
      await by.raw.send(
        dependenciesMessage(note, [
          (h1.edit, [x]),
        ]),
      );
      await by.nextOf(TransportType.dependenciesWanted);
      await by.raw.send(
        dependenciesMessage(note, [
          (h2.edit, [x]),
        ]),
      );
      final third = await by.nextOf(TransportType.dependenciesWanted);
      expect(third[17], 1);
      expect(OperationId.fromUint8List(third, offset: 18), x.edit);
      await by.raw.send(dependenciesMessage(note, [(x.edit, const [])]));
      final ask = await by.nextOf(TransportType.offerThese);
      expect(ask[17], 3);
    }, timeout: short);

    test('an app answering about another edit counts it missing', () async {
      final (by, note) = await toHeads();
      final mine = await by.node.write(note, 80);
      final other = await by.node.write(note, 81);
      by.node.app.entriesOverride = [
        (edit: other.edit, hash: other.hash, length: other.bytes.length),
      ];
      await by.raw.send(
        headsMessage(note, [
          (edit: mine.edit, hash: RecordHash(List.filled(32, 9))),
        ]),
      );
      final ask = await by.nextOf(TransportType.dependenciesWanted);
      expect(OperationId.fromUint8List(ask, offset: 18), mine.edit);
      expect(by.node.others, isEmpty);
    }, timeout: short);

    test('an answer that follows on saves asking again', () async {
      final (by, note) = await toHeads();
      final h = (edit: editAt(92), hash: RecordHash(List.filled(32, 2)));
      final d1 = (edit: editAt(91), hash: RecordHash(List.filled(32, 1)));
      final d0 = (edit: editAt(90), hash: RecordHash(List.filled(32, 0)));
      await by.raw.send(headsMessage(note, [h]));
      await by.nextOf(TransportType.dependenciesWanted);
      await by.raw.send(
        dependenciesMessage(note, [
          (h.edit, [d1]),
          (d1.edit, [d0]),
          (d0.edit, const []),
        ]),
      );
      final ask = await by.nextOf(TransportType.offerThese);
      expect(
        [
          for (var i = 0; i < ask[17]; i++)
            OperationId.fromUint8List(ask, offset: 18 + i * 24),
        ],
        [d0.edit, d1.edit, h.edit],
      );
      expect(
        by.node.channel.sent.where(
          (m) => m[0] == TransportType.dependenciesWanted,
        ),
        hasLength(1),
      );
    }, timeout: short);

    test('a reply follows on as far as one message holds', () async {
      // A straight run of 1,000 edits: one reply carries about 800.
      final by = Raw();
      final note = notesIn(0, 1).single;
      by.node.app.dependenciesOverride = (edits) => [
        for (final e in edits)
          e.hlc.l > 1
              ? [
                  (
                    edit: editAt(e.hlc.l - 1),
                    hash: RecordHash(List.filled(32, 1)),
                  ),
                ]
              : const [],
      ];
      await by.node.chain(note, 1, 1);
      await by.open();
      await by.nextOf(TransportType.buckets);
      await by.raw.send(
        namingEdits(TransportType.dependenciesWanted, note, [editAt(1000)]),
      );
      final answer = await by.nextOf(TransportType.dependencies);
      final count = ByteData.sublistView(answer).getUint16(17);
      expect(count, (65518 - 19) ~/ (26 + 56));
      expect(answer.length, lessThanOrEqualTo(65518));
    }, timeout: short);

    test('a side already ahead walks no further than the heads', () async {
      final (a, b) = nodes();
      await a.chain(noteAt(1), 1, 3);
      b.app.copyFrom(a.app);
      await b.write(noteAt(1), 9, on: [b.app.notes[noteAt(1)]!.last]);
      final (ra, _) = await both(a, b);
      expect(ra.complete, isTrue);
      expect(
        b.channel.sent.where((m) => m[0] == TransportType.dependenciesWanted),
        isEmpty,
      );
    }, timeout: short);

    test(
      'a chain without end is walked no further than 1,024 edits',
      () async {
        final (by, note) = await toHeads();
        OperationId fake(int i) => editAt(1000000 + i);
        RecordHash hashOf(int i) => RecordHash(List.filled(32, i % 251));
        await by.raw.send(
          headsMessage(note, [(edit: fake(0), hash: hashOf(0))]),
        );
        var asks = 0;
        while (true) {
          final message = (await by.raw.receive())!;
          if (message[0] == TransportType.vector) {
            // The whole note, in its place.
            expect(ByteData.sublistView(message).getUint16(17), 0);
            break;
          }
          expect(message[0], TransportType.dependenciesWanted);
          asks++;
          final count = message[17];
          await by.raw.send(
            dependenciesMessage(note, [
              for (var i = 0; i < count; i++)
                () {
                  final edit = OperationId.fromUint8List(
                    message,
                    offset: 18 + i * 24,
                  );
                  final n = edit.hlc.l - 1000000;
                  return (edit, [(edit: fake(n + 1), hash: hashOf(n + 1))]);
                }(),
            ]),
          );
        }
        expect(asks, lessThanOrEqualTo(maxWalk));
        expect(by.node.session.isEnded, isFalse);
      },
      timeout: const Timeout(Duration(seconds: 60)),
    );

    test(
      'a peer that stops being a member mid-walk is asked no more',
      () async {
        var member = true;
        final by = Raw(mayExchange: () => member);
        final note = notesIn(0, 1).single;
        await by.open();
        await by.nextOf(TransportType.notesWanted);
        await by.raw.send(notesPage(0, [summaryOf(note)]));
        await by.nextOf(TransportType.vector);
        await by.raw.send(
          Uint8List(17)
            ..[0] = TransportType.caughtUp
            ..setAll(1, note.bytes),
        );
        await by.nextOf(TransportType.headsWanted);
        member = false;
        await by.raw.send(
          headsMessage(note, [
            (edit: editAt(5), hash: RecordHash(List.filled(32, 5))),
          ]),
        );
        final result = await by.node.session.caughtUp!;
        expect(result.complete, isFalse);
        expect(
          by.node.channel.sent.where(
            (m) => m[0] == TransportType.dependenciesWanted,
          ),
          isEmpty,
        );
      },
      timeout: short,
    );

    test('a note with too many heads is fetched whole', () async {
      final (by, note) = await toHeads();
      await by.raw.send(headsMessage(note, const [], tooMany: true));
      final vector = await by.nextOf(TransportType.vector);
      expect(ByteData.sublistView(vector).getUint16(17), 0);
    }, timeout: short);

    test('dependencies the other side lacks are left out', () async {
      final (by, note) = await toHeads();
      final head = (edit: editAt(50), hash: RecordHash(List.filled(32, 5)));
      await by.raw.send(headsMessage(note, [head]));
      await by.nextOf(TransportType.dependenciesWanted);
      await by.raw.send(dependenciesMessage(note, [(head.edit, null)]));
      // Nothing to offer: on to the next bucket.
      final next = await by.nextOf(TransportType.notesWanted);
      expect(next[1], 1);
    }, timeout: short);

    test('edits found are asked for, oldest first', () async {
      final (by, note) = await toHeads();
      final h = (edit: editAt(52), hash: RecordHash(List.filled(32, 2)));
      final d = (edit: editAt(51), hash: RecordHash(List.filled(32, 1)));
      await by.raw.send(headsMessage(note, [h]));
      await by.nextOf(TransportType.dependenciesWanted);
      await by.raw.send(
        dependenciesMessage(note, [
          (h.edit, [d]),
        ]),
      );
      final second = await by.nextOf(TransportType.dependenciesWanted);
      expect(OperationId.fromUint8List(second, offset: 18), d.edit);
      await by.raw.send(dependenciesMessage(note, [(d.edit, const [])]));
      final ask = await by.nextOf(TransportType.offerThese);
      expect(ask[17], 2);
      expect(OperationId.fromUint8List(ask, offset: 18), d.edit);
      expect(OperationId.fromUint8List(ask, offset: 42), h.edit);
    }, timeout: short);

    test(
      'an answer about fewer edits than asked is asked again for the rest',
      () async {
        final (by, note) = await toHeads();
        final heads = [
          for (var i = 0; i < 3; i++)
            (edit: editAt(60 + i), hash: RecordHash(List.filled(32, i))),
        ];
        await by.raw.send(headsMessage(note, heads));
        final first = await by.nextOf(TransportType.dependenciesWanted);
        expect(first[17], 3);
        await by.raw.send(dependenciesMessage(note, [(heads[0].edit, null)]));
        final rest = await by.nextOf(TransportType.dependenciesWanted);
        expect(rest[17], 2);
        expect(OperationId.fromUint8List(rest, offset: 18), heads[1].edit);
      },
      timeout: short,
    );
  });

  group('walking, the app failing', () {
    test('heads it can\'t give stop this side\'s pull', () async {
      final (a, b) = nodes();
      await a.chain(noteAt(1), 1, 2);
      b.app.keep(noteAt(1), a.app.notes[noteAt(1)]!.first);
      await b.write(noteAt(1), 9, on: [a.app.notes[noteAt(1)]!.first]);
      b.app.failHeads = StateError('disk');
      final (_, rb) = await both(a, b);
      expect(rb.complete, isFalse);
      // Also when answering the other side's walk.
      expect(b.errors, everyElement(isA<StateError>()));
      expect(b.session.isEnded, isFalse);
    }, timeout: short);

    test('not saying what it holds stops this side\'s pull', () async {
      final by = Raw();
      final note = notesIn(0, 1).single;
      await by.open();
      await by.nextOf(TransportType.notesWanted);
      await by.raw.send(notesPage(0, [summaryOf(note)]));
      await by.nextOf(TransportType.vector);
      await by.raw.send(
        Uint8List(17)
          ..[0] = TransportType.caughtUp
          ..setAll(1, note.bytes),
      );
      await by.nextOf(TransportType.headsWanted);
      by.node.app.failEntries = StateError('disk');
      await by.raw.send(
        headsMessage(note, [
          (edit: editAt(5), hash: RecordHash(List.filled(32, 5))),
        ]),
      );
      final result = await by.node.session.caughtUp!;
      expect((result.complete, result.notesWalked), (false, 1));
      expect(by.node.errors, isNotEmpty);
      expect(by.node.session.isEnded, isFalse);
    }, timeout: short);

    test(
      'heads without end from the app are read no further than 257',
      () async {
        final by = Raw();
        final note = notesIn(0, 1).single;
        by.node.app.endlessHeads = true;
        await by.open();
        await by.nextOf(TransportType.notesWanted);
        await by.raw.send(notesPage(0, [summaryOf(note)]));
        await by.nextOf(TransportType.vector);
        await by.raw.send(
          Uint8List(17)
            ..[0] = TransportType.caughtUp
            ..setAll(1, note.bytes),
        );
        await by.nextOf(TransportType.headsWanted);
        // One past the most the other side may send, and perhaps one read
        // ahead.
        expect(by.node.app.headsRead, lessThanOrEqualTo(maxHeads + 2));
      },
      timeout: short,
    );

    test('more heads than the other side would send means a walk', () async {
      final (by, note) = await () async {
        final by = Raw();
        final note = notesIn(0, 1).single;
        by.node.app.headsOverride = [
          for (var i = 0; i <= maxHeads; i++)
            (edit: editAt(i + 1), hash: RecordHash(List.filled(32, 1))),
        ];
        await by.open();
        await by.nextOf(TransportType.notesWanted);
        await by.raw.send(notesPage(0, [summaryOf(note)]));
        await by.nextOf(TransportType.vector);
        await by.raw.send(
          Uint8List(17)
            ..[0] = TransportType.caughtUp
            ..setAll(1, note.bytes),
        );
        return (by, note);
      }();
      final ask = await by.nextOf(TransportType.headsWanted);
      expect(DocumentId(ask.sublist(1)), note);
    }, timeout: short);

    test('answers of the wrong length are the app\'s failure', () async {
      final by = Raw();
      final note = notesIn(0, 1).single;
      await by.node.chain(note, 1, 1);
      by.node.app
        ..dependenciesOverride = ((_) => const [])
        ..entriesOverride = const [];
      await by.open();
      await by.nextOf(TransportType.buckets);
      await by.raw.send(
        namingEdits(TransportType.dependenciesWanted, note, [editAt(1)]),
      );
      final deps = await by.nextOf(TransportType.dependencies);
      expect(deps[43], 0);
      await by.raw.send(
        namingEdits(TransportType.offerThese, note, [editAt(1)]),
      );
      await by.nextOf(TransportType.caughtUp);
      expect(by.node.errors, hasLength(2));
    }, timeout: short);
  });

  group('answering a walk', () {
    Future<Raw> opened() async {
      final by = Raw();
      await by.node.chain(notesIn(0, 1).single, 1, 3);
      await by.open();
      await by.nextOf(TransportType.buckets);
      return by;
    }

    test('heads are sent, or said to be too many', () async {
      final by = await opened();
      final note = notesIn(0, 1).single;
      await by.raw.send(
        namingEdits(TransportType.headsWanted, note, const []).sublist(0, 17),
      );
      final heads = await by.nextOf(TransportType.heads);
      expect((heads[17], ByteData.sublistView(heads).getUint16(18)), (0, 1));
      by.node.app.headsOverride = [
        for (var i = 0; i <= maxHeads; i++)
          (edit: editAt(i + 1), hash: RecordHash(List.filled(32, 1))),
      ];
      await by.raw.send(
        namingEdits(TransportType.headsWanted, note, const []).sublist(0, 17),
      );
      final over = await by.nextOf(TransportType.heads);
      expect((over[17], over.length), (1, 20));
    }, timeout: short);

    test('dependencies are sent as far as one message holds', () async {
      final by = await opened();
      final note = notesIn(0, 1).single;
      final asked = [for (var i = 0; i < maxEditsAsked; i++) editAt(i + 1)];
      by.node.app.dependenciesOverride = (edits) => [
        for (final _ in edits)
          [
            for (var j = 0; j < maxDependencies; j++)
              (edit: editAt(5000 + j), hash: RecordHash(List.filled(32, 3))),
          ],
      ];
      await by.raw.send(
        namingEdits(TransportType.dependenciesWanted, note, asked),
      );
      final answer = await by.nextOf(TransportType.dependencies);
      final per = 26 + maxDependencies * 56;
      final count = ByteData.sublistView(answer).getUint16(17);
      expect(count, (65518 - 19) ~/ per);
      expect(answer.length, 19 + count * per);
    }, timeout: short);

    test('the app\'s wrong answers are refused, and heard of', () async {
      final by = await opened();
      final note = notesIn(0, 1).single;
      final held = by.node.app.notes[note]!;
      by.node.app
        ..entriesOverride = [
          // Not the edit asked about.
          (
            edit: held[1].edit,
            hash: held[1].hash,
            length: held[1].bytes.length,
          ),
        ]
        ..dependenciesOverride = ((edits) => [
          List.filled(maxDependencies + 1, (
            edit: held[0].edit,
            hash: held[0].hash,
          )),
        ]);
      await by.raw.send(
        namingEdits(TransportType.offerThese, note, [editAt(1)]),
      );
      await by.nextOf(TransportType.caughtUp);
      await by.raw.send(
        namingEdits(TransportType.dependenciesWanted, note, [held[2].edit]),
      );
      final deps = await by.nextOf(TransportType.dependencies);
      expect(deps[43], 0);
      expect(by.node.errors, hasLength(1));
      expect(
        by.node.channel.sent.where((m) => m[0] == TransportType.offer),
        isEmpty,
      );
    }, timeout: short);

    test('an app failing while following on stops following', () async {
      final by = await opened();
      final note = notesIn(0, 1).single;
      var calls = 0;
      by.node.app.dependenciesOverride = (edits) {
        if (calls++ > 0) throw StateError('disk');
        return [
          for (final _ in edits)
            [
              for (var j = 0; j < maxDependencies; j++)
                (edit: editAt(7000 + j), hash: RecordHash(List.filled(32, 3))),
            ],
        ];
      };
      await by.raw.send(
        namingEdits(TransportType.dependenciesWanted, note, [editAt(1)]),
      );
      final answer = await by.nextOf(TransportType.dependencies);
      // The one asked about, then the batch it failed on, as not held.
      expect(ByteData.sublistView(answer).getUint16(17), 1 + maxEditsAsked);
      expect(by.node.errors, hasLength(1));
    }, timeout: short);

    test('an ask to offer edits it lacks offers none, and says so', () async {
      final by = await opened();
      final note = notesIn(0, 1).single;
      final held = by.node.app.notes[note]!;
      await by.raw.send(
        namingEdits(TransportType.offerThese, note, [
          editAt(999),
          held[0].edit,
        ]),
      );
      final offer = await by.nextOf(TransportType.offer);
      expect(offer[17], 1);
      await by.raw.send(Uint8List(9)..[0] = TransportType.want);
      await by.nextOf(TransportType.caughtUp);
      await by.raw.send(
        namingEdits(TransportType.offerThese, note, [editAt(999)]),
      );
      await by.nextOf(TransportType.caughtUp);
      expect(by.node.errors, isEmpty);
    }, timeout: short);

    test(
      'a peer not a member learns nothing of heads or dependencies',
      () async {
        var member = true;
        final by = Raw(mayExchange: () => member);
        final note = notesIn(0, 1).single;
        await by.node.chain(note, 1, 2);
        await by.open();
        await by.nextOf(TransportType.buckets);
        member = false;
        await by.raw.send(
          namingEdits(TransportType.headsWanted, note, const []).sublist(0, 17),
        );
        final heads = await by.nextOf(TransportType.heads);
        expect(heads.length, 20);
        final edit = by.node.app.notes[note]!.last.edit;
        await by.raw.send(
          namingEdits(TransportType.dependenciesWanted, note, [edit]),
        );
        final deps = await by.nextOf(TransportType.dependencies);
        expect(
          (ByteData.sublistView(deps).getUint16(17), deps[43], deps.length),
          (1, 0, 45),
        );
        await by.raw.send(namingEdits(TransportType.offerThese, note, [edit]));
        await by.nextOf(TransportType.caughtUp);
        expect(
          by.node.channel.sent.where((m) => m[0] == TransportType.offer),
          isEmpty,
        );
      },
      timeout: short,
    );

    test(
      'an app failing to answer is heard of, and answered with nothing',
      () async {
        final by = await opened();
        final note = notesIn(0, 1).single;
        by.node.app
          ..failHeads = StateError('disk')
          ..dependenciesOverride = (_) => throw StateError('disk');
        await by.raw.send(
          namingEdits(TransportType.headsWanted, note, const []).sublist(0, 17),
        );
        expect((await by.nextOf(TransportType.heads)).length, 20);
        await by.raw.send(
          namingEdits(TransportType.dependenciesWanted, note, [editAt(1)]),
        );
        final deps = await by.nextOf(TransportType.dependencies);
        expect(deps[43], 0);
        expect(by.node.errors, hasLength(2));
        expect(by.node.session.isEnded, isFalse);
      },
      timeout: short,
    );
  });

  group('members only', () {
    test('a peer not a member is told nothing of the notes', () async {
      final (a, b) = nodes(bMay: () => false);
      await b.chain(noteAt(1), 1, 2);
      a.session;
      expect(await b.session.caughtUp!, (
        bucketsDiffering: 0,
        notesAsked: 0,
        notesWalked: 0,
        complete: false,
      ));
      expect(b.channel.sent.map((m) => m[0]), [TransportType.hello]);
      await pumpEventQueue(times: 50);
      expect(heldBy(a), isEmpty);
    }, timeout: short);

    test(
      'a peer that stops being a member is asked for no more pages',
      () async {
        var member = true;
        final by = Raw(mayExchange: () => member);
        final note = notesIn(0, 1).single;
        await by.node.chain(note, 1, 1);
        final same = NoteSummary(
          note,
          NoteSummary.of(by.node.app.headsIn(by.node.app.notes[note]!)),
        );
        await by.open();
        await by.nextOf(TransportType.notesWanted);
        member = false;
        // Nothing in it differs, and more follows.
        await by.raw.send(notesPage(0, [same], more: true));
        expect((await by.node.session.caughtUp!).complete, isFalse);
        await pumpEventQueue(times: 50);
        expect(
          by.node.channel.sent.where((m) => m[0] == TransportType.notesWanted),
          hasLength(1),
        );
      },
      timeout: short,
    );

    test(
      'a peer that stops being a member mid-pull is asked no more',
      () async {
        var member = true;
        final by = Raw(mayExchange: () => member);
        final crowded = notesIn(0, 2);
        await by.open();
        await by.nextOf(TransportType.notesWanted);
        member = false;
        await by.raw.send(
          notesPage(0, [summaryOf(crowded[0]), summaryOf(crowded[1])]),
        );
        expect((await by.node.session.caughtUp!).complete, isFalse);
        await pumpEventQueue(times: 50);
        expect(
          by.node.channel.sent.where((m) => m[0] == TransportType.vector),
          isEmpty,
        );
      },
      timeout: short,
    );

    test(
      'a peer that stops being a member mid-pull is answered with nothing',
      () async {
        var member = true;
        final by = Raw(mayExchange: () => member);
        await by.node.chain(notesIn(0, 1).single, 1, 2);
        await by.open();
        await by.nextOf(TransportType.buckets);
        member = false;
        await by.raw.send(notesWanted(0));
        final page = await by.nextOf(TransportType.notes);
        expect(ByteData.sublistView(page).getUint16(3), 0);
        await by.raw.send(vectorMessage(notesIn(0, 1).single, const []));
        await by.nextOf(TransportType.caughtUp);
        expect(by.node.app.asked.where((q) => q == 'editsAfter'), isEmpty);
      },
      timeout: short,
    );
  });

  group('the app', () {
    test('failing to sum up its notes stops only catching up', () async {
      final (a, b) = nodes();
      a.app.failSummaries = StateError('disk');
      await a.chain(noteAt(1), 1, 1);
      b.session;
      expect((await a.session.caughtUp!).complete, isFalse);
      expect(a.errors.single, isA<StateError>());
      expect(a.session.isEnded, isFalse);
      // b waits for buckets that never come, and pulls nothing.
      await pumpEventQueue(times: 50);
      expect(b.channel.sent.map((m) => m[0]), [
        TransportType.hello,
        TransportType.buckets,
      ]);
    }, timeout: short);

    test('an app too slow to list edits still lets the pull go on', () async {
      final by = Raw(appTime: const Duration(milliseconds: 50));
      final note = notesIn(0, 1).single;
      await by.node.chain(note, 1, 1);
      by.node.app.hangEditsAfter = true;
      await by.open();
      await by.nextOf(TransportType.buckets);
      await by.raw.send(vectorMessage(note, const []));
      final caught = await by.nextOf(TransportType.caughtUp);
      expect(DocumentId(caught.sublist(1)), note);
      expect(by.node.errors.single, isA<TimeoutException>());
      expect(by.node.session.isEnded, isFalse);
    }, timeout: short);

    test('notes out of order from the app are not sent', () async {
      final by = Raw();
      by.node.app.failSummaries = null;
      await by.node.chain(noteAt(1), 1, 1);
      final bad = _Unordered(by.node.app);
      final (ours, theirs) = MemoryChannel.pair();
      final session = RecordSession(
        channel: theirs,
        engram: engram,
        peer: Object(),
        engramLimits: sizes,
        checker: RecordChecker(
          policy: by.node.policy,
          onAppError: (_, _) {},
          limits: const ConnectionLimits(),
        ),
        store: by.node.app,
        budget: RecordBudget(),
        onAppError: (error, _) => by.node.errors.add(error),
        notes: bad,
      );
      await ours.send(helloOf(sizes));
      expect((await session.caughtUp!).complete, isFalse);
      expect(by.node.errors.single, isA<StateError>());
      session.close();
    }, timeout: short);
  });

  group('the app, failing', () {
    test('a version it can\'t give stops this side\'s pull', () async {
      final (a, b) = nodes();
      await a.chain(noteAt(1), 1, 1);
      b.app.failVersion = StateError('disk');
      final (ra, rb) = await both(a, b);
      expect(rb.complete, isFalse);
      expect(rb.notesAsked, 0);
      expect(b.errors.single, isA<StateError>());
      expect(ra.complete, isTrue);
      expect(b.session.isEnded, isFalse);
    }, timeout: short);

    test(
      'notes it can\'t list while comparing stop this side\'s pull',
      () async {
        final (a, b) = nodes();
        await a.chain(noteAt(1), 1, 1);
        await b.chain(noteAt(2), 10, 1);
        b.app.failListing = true;
        final (_, rb) = await both(a, b);
        expect(rb.complete, isFalse);
        expect(rb.notesAsked, 0);
        expect(b.errors, isNotEmpty);
        expect(b.session.isEnded, isFalse);
      },
      timeout: short,
    );

    test('a record length past the cap is not offered', () async {
      final (a, b) = nodes();
      await a.chain(noteAt(1), 1, 1);
      a.app.lengthOverride = sizes.recordCap + 1;
      final (_, rb) = await both(a, b);
      expect(rb.complete, isTrue);
      expect(a.errors, everyElement(isA<ArgumentError>()));
      expect(a.errors, hasLength(2));
      expect(heldBy(b), isEmpty);
      expect(a.channel.sent.where((m) => m[0] == TransportType.offer), isEmpty);
    }, timeout: short);

    test(
      'a page the app lists out of order is sent as far as it was right',
      () async {
        final by = Raw();
        final right = notesIn(0, 2);
        await by.node.chain(right[1], 1, 1);
        await by.open();
        await by.nextOf(TransportType.buckets);
        by.node.app.notes[right[0]] = by.node.app.notes[right[1]]!;
        by.node.app.reverse = true;
        await by.raw.send(notesWanted(0));
        final page = await by.nextOf(TransportType.notes);
        expect((page[2], ByteData.sublistView(page).getUint16(3)), (0, 1));
        expect(by.node.errors.single, isA<StateError>());
        expect(by.node.session.isEnded, isFalse);
      },
      timeout: short,
    );
  });

  group('the protocol', () {
    Future<void> broken(
      Future<void> Function(Raw by) steps, {
      bool open = true,
    }) async {
      final by = Raw();
      await by.node.chain(notesIn(0, 1).single, 1, 1);
      if (open) {
        await by.open();
        await by.nextOf(TransportType.buckets);
      } else {
        await by.hello();
      }
      await steps(by);
      expect(await by.node.session.done, SessionEnd.protocolBroken);
    }

    final page = notesIn(0, 3);

    for (final (name, steps) in <(String, Future<void> Function(Raw))>[
      ('buckets twice', (by) => by.raw.send(bucketsOf(List.filled(8192, 1)))),
      ('buckets short', (by) => by.raw.send(bucketsOf(List.filled(8191, 1)))),
      (
        'notes not asked for',
        (by) async {
          // Answering its first ask, then once more.
          await by.nextOf(TransportType.notesWanted);
          await by.raw.send(notesPage(0, const []));
          await by.raw.send(notesPage(0, const []));
        },
      ),
      (
        'notes for another bucket',
        (by) async {
          await by.nextOf(TransportType.notesWanted);
          await by.raw.send(notesPage(1, const []));
        },
      ),
      (
        'notes out of order',
        (by) async {
          await by.nextOf(TransportType.notesWanted);
          await by.raw.send(
            notesPage(0, [summaryOf(page[1]), summaryOf(page[0])]),
          );
        },
      ),
      (
        'a note in the wrong bucket',
        (by) async {
          await by.nextOf(TransportType.notesWanted);
          await by.raw.send(notesPage(0, [summaryOf(notesIn(1, 1).single)]));
        },
      ),
      (
        'more notes promised with none sent',
        (by) async {
          await by.nextOf(TransportType.notesWanted);
          await by.raw.send(notesPage(0, const [], more: true));
        },
      ),
      (
        'more notes than a page',
        (by) async {
          await by.nextOf(TransportType.notesWanted);
          await by.raw.send(notesPage(0, const [], count: maxNotesPerPage + 1));
        },
      ),
      (
        'a page that says more but has fewer',
        (by) async {
          await by.nextOf(TransportType.notesWanted);
          await by.raw.send(notesPage(0, [summaryOf(page[0])], count: 2));
        },
      ),
      (
        'a pull while another is answered',
        (by) async {
          by.node.app.hangEditsAfter = true;
          await by.raw.send(vectorMessage(page[0], const []));
          await by.raw.send(notesWanted(0));
        },
      ),
      (
        'a malformed ask for notes',
        (by) => by.raw.send(notesWanted(0)..[2] = 2),
      ),
      (
        'an ask for notes with stray bytes',
        (by) => by.raw.send(notesWanted(0)..[5] = 1),
      ),
      (
        'a vector of too many writers',
        (by) => by.raw.send(
          vectorMessage(page[0], const [], count: maxVectorWriters + 1),
        ),
      ),
      (
        'a vector naming a writer twice',
        (by) => by.raw.send(
          vectorMessage(page[0], [
            (writer: writerId, clock: HybridLogicalClock(l: 1, c: 0)),
            (writer: writerId, clock: HybridLogicalClock(l: 2, c: 0)),
          ]),
        ),
      ),
      (
        'a vector cut short',
        (by) => by.raw.send(vectorMessage(page[0], const [], count: 1)),
      ),
      (
        'caught up on a note not asked about',
        (by) => by.raw.send(
          Uint8List(17)
            ..[0] = TransportType.caughtUp
            ..setAll(1, page[0].bytes),
        ),
      ),
      ('a type no one uses', (by) => by.raw.send([20])),
    ]) {
      test('$name breaks it', () => broken(steps), timeout: short);
    }

    test('a vector of the most writers is answered', () async {
      final by = Raw();
      final note = notesIn(0, 1).single;
      await by.node.chain(note, 1, 1);
      await by.open();
      await by.nextOf(TransportType.buckets);
      await by.raw.send(
        vectorMessage(note, [
          for (var i = 0; i < maxVectorWriters; i++)
            (
              writer: PeerId.parse(
                '00000000-0000-4000-8000-${i.toRadixString(16).padLeft(12, '0')}',
              ),
              clock: HybridLogicalClock(l: 1, c: 0),
            ),
        ]),
      );
      // None of them is its writer, so its one edit is offered.
      final offer = await by.nextOf(TransportType.offer);
      expect(offer[17], 1);
      await by.raw.send(Uint8List(9)..[0] = TransportType.want);
      await by.nextOf(TransportType.caughtUp);
      expect(by.node.session.isEnded, isFalse);
    }, timeout: short);

    test('a page flagged other than more or not breaks it', () async {
      await broken((by) async {
        await by.nextOf(TransportType.notesWanted);
        await by.raw.send(notesPage(0, [summaryOf(page[0])])..[2] = 2);
      });
    }, timeout: short);

    test(
      'a page of more than 256 notes breaks it',
      () async {
        final many = notesIn(0, maxNotesPerPage + 1);
        await broken((by) async {
          await by.nextOf(TransportType.notesWanted);
          await by.raw.send(notesPage(0, [for (final n in many) summaryOf(n)]));
        });
      },
      timeout: const Timeout(Duration(seconds: 60)),
    );

    test('a vector of more than 2,048 writers breaks it', () async {
      await broken(
        (by) => by.raw.send(
          vectorMessage(page[0], [
            for (var i = 0; i <= maxVectorWriters; i++)
              (
                writer: PeerId.parse(
                  '00000000-0000-4000-8000-${i.toRadixString(16).padLeft(12, '0')}',
                ),
                clock: HybridLogicalClock(l: 1, c: 0),
              ),
          ]),
        ),
      );
    }, timeout: short);

    test(
      'caught up on another note than the one asked about breaks it',
      () async {
        await broken((by) async {
          await by.nextOf(TransportType.notesWanted);
          await by.raw.send(notesPage(0, [summaryOf(page[1])]));
          await by.nextOf(TransportType.vector);
          await by.raw.send(
            Uint8List(17)
              ..[0] = TransportType.caughtUp
              ..setAll(1, page[2].bytes),
          );
        });
      },
      timeout: short,
    );

    group('walking back', () {
      Future<void> brokenAtHeads(
        Future<void> Function(Raw by, DocumentId note) steps,
      ) async {
        final by = Raw();
        final note = notesIn(0, 1).single;
        await by.open();
        await by.nextOf(TransportType.notesWanted);
        await by.raw.send(notesPage(0, [summaryOf(note)]));
        await by.nextOf(TransportType.vector);
        await by.raw.send(
          Uint8List(17)
            ..[0] = TransportType.caughtUp
            ..setAll(1, note.bytes),
        );
        await by.nextOf(TransportType.headsWanted);
        await steps(by, note);
        expect(await by.node.session.done, SessionEnd.protocolBroken);
      }

      final head = (edit: editAt(70), hash: RecordHash(List.filled(32, 7)));
      final dep = (edit: editAt(69), hash: RecordHash(List.filled(32, 6)));

      Future<void> toDependencies(Raw by, DocumentId note) async {
        await by.raw.send(headsMessage(note, [head]));
        await by.nextOf(TransportType.dependenciesWanted);
      }

      for (final (name, steps)
          in <(String, Future<void> Function(Raw, DocumentId))>[
            (
              'heads of another note',
              (by, note) => by.raw.send(headsMessage(notesIn(0, 2)[1], [head])),
            ),
            (
              'too many heads, with some',
              (by, note) =>
                  by.raw.send(headsMessage(note, [head], tooMany: true)),
            ),
            (
              'a heads flag past 1',
              (by, note) => by.raw.send(headsMessage(note, const [])..[17] = 2),
            ),
            (
              'more heads than allowed',
              (by, note) => by.raw.send(
                headsMessage(note, const [], count: maxHeads + 1),
              ),
            ),
            (
              'more heads than allowed, each sent',
              (by, note) => by.raw.send(
                headsMessage(note, [
                  for (var i = 0; i <= maxHeads; i++)
                    (edit: editAt(i + 1), hash: head.hash),
                ]),
              ),
            ),
            (
              'a head named twice',
              (by, note) => by.raw.send(headsMessage(note, [head, head])),
            ),
            (
              'heads cut short',
              (by, note) =>
                  by.raw.send(headsMessage(note, [head]).sublist(0, 30)),
            ),
            (
              'heads twice',
              (by, note) async {
                await by.raw.send(headsMessage(note, const []));
                await by.raw.send(headsMessage(note, const []));
              },
            ),
            (
              'dependencies of no edit',
              (by, note) async {
                await toDependencies(by, note);
                await by.raw.send(dependenciesMessage(note, const []));
              },
            ),
            (
              'dependencies of more edits than asked',
              (by, note) async {
                await toDependencies(by, note);
                await by.raw.send(
                  dependenciesMessage(note, [
                    (head.edit, null),
                    (dep.edit, null),
                  ]),
                );
              },
            ),
            (
              'dependencies of an edit not asked about',
              (by, note) async {
                await toDependencies(by, note);
                await by.raw.send(
                  dependenciesMessage(note, [(dep.edit, null)]),
                );
              },
            ),
            (
              'an extra answer for an edit not named',
              (by, note) async {
                await toDependencies(by, note);
                await by.raw.send(
                  dependenciesMessage(note, [
                    (head.edit, const []),
                    (dep.edit, const []),
                  ]),
                );
              },
            ),
            (
              'an extra answer twice',
              (by, note) async {
                await toDependencies(by, note);
                await by.raw.send(
                  dependenciesMessage(note, [
                    (head.edit, [dep]),
                    (dep.edit, const []),
                    (dep.edit, const []),
                  ]),
                );
              },
            ),
            (
              'dependencies of another note',
              (by, note) async {
                await toDependencies(by, note);
                await by.raw.send(
                  dependenciesMessage(notesIn(0, 2)[1], [(head.edit, null)]),
                );
              },
            ),
            (
              'a held flag past 1',
              (by, note) async {
                await toDependencies(by, note);
                await by.raw.send(
                  dependenciesMessage(note, [(head.edit, null)])..[43] = 2,
                );
              },
            ),
            (
              'dependencies of an edit not held',
              (by, note) async {
                await toDependencies(by, note);
                await by.raw.send(
                  dependenciesMessage(note, [(head.edit, null)])..[44] = 1,
                );
              },
            ),
            (
              'dependencies of an edit said not to be held',
              (by, note) async {
                await toDependencies(by, note);
                await by.raw.send(
                  dependenciesMessage(note, [
                    (head.edit, [dep]),
                  ])..[43] = 0,
                );
              },
            ),
            (
              'dependencies of an edit not held, shaped as more answers',
              (by, note) async {
                // 13 dependencies of 56 bytes are 28 answers of 26: read
                // as answers, they would pass.
                final heads = [
                  for (var i = 0; i < 29; i++)
                    (edit: editAt(200 + i), hash: head.hash),
                ];
                await by.raw.send(headsMessage(note, heads));
                final ask = await by.nextOf(TransportType.dependenciesWanted);
                final asked = [
                  for (var i = 0; i < ask[17]; i++)
                    OperationId.fromUint8List(ask, offset: 18 + i * 24),
                ];
                expect(asked, hasLength(29));
                final out = BytesBuilder()
                  ..addByte(TransportType.dependencies)
                  ..add(note.bytes)
                  ..add([0, 29])
                  ..add(asked[0].toUint8List())
                  ..addByte(0)
                  ..addByte(13);
                for (final edit in asked.skip(1)) {
                  out
                    ..add(edit.toUint8List())
                    ..addByte(0)
                    ..addByte(0);
                }
                await by.raw.send(out.toBytes());
              },
            ),
            (
              'more dependencies than a record has',
              (by, note) async {
                await toDependencies(by, note);
                await by.raw.send(
                  dependenciesMessage(note, [
                    (head.edit, List.filled(maxDependencies + 1, dep)),
                  ]),
                );
              },
            ),
            (
              'dependencies cut short',
              (by, note) async {
                await toDependencies(by, note);
                final full = dependenciesMessage(note, [
                  (head.edit, [dep]),
                ]);
                await by.raw.send(full.sublist(0, full.length - 1));
              },
            ),
            (
              'dependencies running on',
              (by, note) async {
                await toDependencies(by, note);
                await by.raw.send(
                  Uint8List.fromList([
                    ...dependenciesMessage(note, [(head.edit, null)]),
                    0,
                  ]),
                );
              },
            ),
            (
              'an entry cut short',
              (by, note) async {
                await toDependencies(by, note);
                await by.raw.send(
                  dependenciesMessage(note, [(head.edit, null)]).sublist(0, 30),
                );
              },
            ),
            (
              'dependencies not asked for',
              (by, note) async {
                await by.raw.send(headsMessage(note, const []));
                await by.raw.send(
                  dependenciesMessage(note, [(head.edit, null)]),
                );
              },
            ),
          ]) {
        test('$name breaks it', () => brokenAtHeads(steps), timeout: short);
      }
    });

    for (final (name, message) in <(String, Uint8List Function())>[
      (
        'an ask for heads of the wrong length',
        () => Uint8List(18)..[0] = TransportType.headsWanted,
      ),
      (
        'an ask for no edits',
        () => namingEdits(
          TransportType.dependenciesWanted,
          notesIn(0, 1).single,
          const [],
        ),
      ),
      (
        'an ask for too many edits',
        () => namingEdits(TransportType.offerThese, notesIn(0, 1).single, [
          for (var i = 0; i <= maxEditsAsked; i++) editAt(i + 1),
        ]),
      ),
      (
        'an ask for edits cut short',
        () => namingEdits(TransportType.offerThese, notesIn(0, 1).single, [
          editAt(1),
        ]).sublist(0, 30),
      ),
      (
        'an ask for edits too short to read',
        () => Uint8List(10)..[0] = TransportType.dependenciesWanted,
      ),
    ]) {
      test('$name breaks it', () async {
        final by = Raw();
        await by.node.chain(notesIn(0, 1).single, 1, 1);
        await by.open();
        await by.nextOf(TransportType.buckets);
        await by.raw.send(message());
        expect(await by.node.session.done, SessionEnd.protocolBroken);
      }, timeout: short);
    }

    test('heads not asked for break it', () async {
      final by = Raw();
      await by.open();
      await by.nextOf(TransportType.buckets);
      await by.raw.send(headsMessage(notesIn(0, 1).single, const []));
      expect(await by.node.session.done, SessionEnd.protocolBroken);
    }, timeout: short);

    test('an ask for heads while another pull is answered breaks it', () async {
      final by = Raw();
      final note = notesIn(0, 1).single;
      await by.node.chain(note, 1, 1);
      by.node.app.hangEditsAfter = true;
      await by.open();
      await by.nextOf(TransportType.buckets);
      await by.raw.send(vectorMessage(note, const []));
      await by.raw.send(
        namingEdits(TransportType.headsWanted, note, const []).sublist(0, 17),
      );
      expect(await by.node.session.done, SessionEnd.protocolBroken);
    }, timeout: short);

    test('a pull before buckets breaks it', () async {
      final by = Raw();
      by.node.app.failSummaries = StateError('so it never sends its own');
      await by.hello();
      await by.raw.send(notesWanted(0));
      expect(await by.node.session.done, SessionEnd.protocolBroken);
    }, timeout: short);

    test('a session without a note index takes buckets, but no pull', () async {
      final (ours, theirs) = MemoryChannel.pair();
      final node = Node(theirs, withIndex: false);
      expect(node.session.caughtUp, isNull);
      await ours.send(helloOf(sizes));
      await ours.send(bucketsOf(List.filled(8192, 1)));
      await pumpEventQueue(times: 20);
      expect(node.session.isEnded, isFalse);
      await ours.send(notesWanted(0));
      expect(await node.session.done, SessionEnd.protocolBroken);
    }, timeout: short);

    test('notes from any later page start after the last one', () async {
      final by = Raw();
      final crowded = notesIn(0, 3);
      await by.node.chain(crowded[0], 1, 1);
      await by.open();
      await by.nextOf(TransportType.notesWanted);
      // A page that says more, then one that goes back: broken.
      await by.raw.send(notesPage(0, [summaryOf(crowded[1])], more: true));
      // It lacks that note, so asks after it first.
      await by.nextOf(TransportType.vector);
      await by.raw.send(
        Uint8List(17)
          ..[0] = TransportType.caughtUp
          ..setAll(1, crowded[1].bytes),
      );
      // Still different, so it asks for the note's heads: none.
      await by.nextOf(TransportType.headsWanted);
      await by.raw.send(headsMessage(crowded[1], const []));
      final next = await by.nextOf(TransportType.notesWanted);
      expect(next[2], 1);
      expect(DocumentId(next.sublist(3)), crowded[1]);
      await by.raw.send(notesPage(0, [summaryOf(crowded[1])]));
      expect(await by.node.session.done, SessionEnd.protocolBroken);
    }, timeout: short);
  });

  test('ending mid-pull completes it, incomplete', () async {
    final by = Raw();
    await by.open();
    await by.nextOf(TransportType.notesWanted);
    by.node.session.close();
    expect((await by.node.session.caughtUp!).complete, isFalse);
  }, timeout: short);
}

const pinnedSummary =
    'a6c07cf8670d8cb842a686ed8db9bfd8fff71fe6a2beb60c3110ed11640a6ebc';
const pinnedBucket = 89;

/// Gives its notes out of order.
final class _Unordered implements NoteIndex {
  _Unordered(this._inner);
  final Notes _inner;

  @override
  Stream<NoteSummary> summaries(
    EnsembleId engram, {
    int? bucket,
    DocumentId? after,
  }) => Stream.fromIterable([summaryOf(noteAt(2)), summaryOf(noteAt(1))]);

  @override
  Future<List<VersionEntry>> versionOf(EnsembleId e, DocumentId d) =>
      _inner.versionOf(e, d);

  @override
  Stream<OfferEntry> editsAfter(
    EnsembleId e,
    DocumentId d,
    List<VersionEntry> v,
  ) => _inner.editsAfter(e, d, v);

  @override
  Stream<({OperationId edit, RecordHash hash})> headsOf(
    EnsembleId e,
    DocumentId d,
  ) => _inner.headsOf(e, d);

  @override
  Future<List<List<Dependency>?>> dependenciesOf(
    EnsembleId e,
    DocumentId d,
    List<OperationId> edits,
  ) => _inner.dependenciesOf(e, d, edits);

  @override
  Future<List<OfferEntry?>> entriesOf(
    EnsembleId e,
    DocumentId d,
    List<OperationId> edits,
  ) => _inner.entriesOf(e, d, edits);
}
