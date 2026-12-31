// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

/// Working out what each side is missing: records-and-files.md question 4.
///
/// Each side sums up each note as a hash of its heads, sorts the notes into
/// 256 buckets, and sends one hash per bucket. For each bucket that differs,
/// each side asks for the other's notes in it, a page at a time, and for
/// each note that differs sends its version vector; the other side offers
/// what is newer than that, then says it has caught up. Nothing is
/// remembered between connections.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/dart.dart';

import '../connection/ensemble_id.dart';
import '../crdt_types.dart';
import 'document_id.dart';
import 'record_format.dart';
import 'record_transport.dart';

/// How many buckets the notes are sorted into.
const bucketCount = 256;

/// The most notes in one page of a bucket: 48 bytes each, so 12 KiB.
const maxNotesPerPage = 256;

/// The most writers in a version vector: 24 bytes each, so 48 KiB, in one
/// message. A device with more leaves out those it heard from longest ago;
/// the other side then offers their edits again, and they cost an offer
/// entry each to turn down.
const maxVectorWriters = 2048;

/// The length of a note's summary, and of a bucket's hash.
const summaryLength = 32;

/// One note, summed up by the heads of its accepted edits.
final class NoteSummary {
  /// [heads] is the [summaryLength] bytes [NoteSummary.of] gives.
  NoteSummary(this.document, List<int> heads)
    : heads = Uint8List.fromList(heads) {
    if (heads.length != summaryLength) {
      throw ArgumentError.value(
        heads.length,
        'heads',
        'must be $summaryLength bytes',
      );
    }
  }

  /// The summary every peer computes for a note whose accepted edits have
  /// [heads] as their heads: those no other accepted edit builds on. There
  /// must be at least one; a note with no accepted edit isn't listed.
  ///
  /// SHA-256 of a context string, then each head's edit ID and record hash,
  /// in order of edit ID.
  static Uint8List of(Iterable<({OperationId edit, RecordHash hash})> heads) {
    final sorted = [
      for (final head in heads)
        (id: head.edit.toUint8List(), hash: head.hash.bytes),
    ]..sort((a, b) => compareBytes(a.id, b.id));
    if (sorted.isEmpty) {
      throw ArgumentError.value(heads, 'heads', 'must not be empty');
    }
    final sink = const DartSha256().newHashSink()..add(_noteContext);
    for (final head in sorted) {
      sink
        ..add(head.id)
        ..add(head.hash);
    }
    sink.close();
    return Uint8List.fromList(sink.hashBytes);
  }

  /// The note.
  final DocumentId document;

  /// Its summary.
  final Uint8List heads;

  @override
  bool operator ==(Object other) =>
      other is NoteSummary &&
      other.document == document &&
      compareBytes(other.heads, heads) == 0;

  @override
  int get hashCode => Object.hash(document, Object.hashAll(heads));
}

/// One writer's latest accepted edit to a note.
typedef VersionEntry = ({PeerId writer, HybridLogicalClock clock});

/// What the app knows of its notes, for [CatchUp]. Each answer counts
/// accepted records only, never pending or quarantined ones.
abstract interface class NoteIndex {
  /// The notes of [engram] holding an accepted edit, in order of document
  /// ID: only those in [bucket], if given, and only those after [after], if
  /// given. The package reads only as far as it needs, and cancels.
  Stream<NoteSummary> summaries(
    EnsembleId engram, {
    int? bucket,
    DocumentId? after,
  });

  /// The latest accepted edit from each writer of [document], or none if
  /// it holds no accepted edit to it.
  Future<List<VersionEntry>> versionOf(EnsembleId engram, DocumentId document);

  /// The accepted edits to [document] newer than [vector], in dependency
  /// order: those of a writer it doesn't name, and those of a writer it
  /// names later than its clock. Read only as fast as they are offered.
  Stream<OfferEntry> editsAfter(
    EnsembleId engram,
    DocumentId document,
    List<VersionEntry> vector,
  );
}

/// The bucket of [document]: the first byte of SHA-256 of a context string
/// and its ID. Not its own first byte, since a ULID starts with the time.
int bucketOf(DocumentId document) => const DartSha256().hashSync([
  ..._bucketContext,
  ...document.bytes,
]).bytes[0];

/// Orders byte strings as unsigned bytes, the shorter first on a tie.
int compareBytes(List<int> a, List<int> b) {
  final n = a.length < b.length ? a.length : b.length;
  for (var i = 0; i < n; i++) {
    if (a[i] != b[i]) return a[i] - b[i];
  }
  return a.length - b.length;
}

final _noteContext = utf8.encode('brainframe-sync note summary v0');
final _bucketContext = utf8.encode('brainframe-sync bucket v0');
final _bucketHashContext = utf8.encode('brainframe-sync bucket hash v0');

/// How far one connection's catching up got.
typedef CatchUpResult = ({
  /// The buckets that differed.
  int bucketsDiffering,

  /// The notes it sent a version vector for.
  int notesAsked,

  /// Whether it went through every bucket that differed. False if the app
  /// failed or was too slow, the peer stopped being a member, or the
  /// session ended first.
  bool complete,
});

/// What [CatchUp] needs of the session it runs in.
final class CatchUpLink {
  /// Links a [CatchUp] to its session.
  const CatchUpLink({
    required this.send,
    required this.offer,
    required this.mayExchange,
    required this.onAppError,
    required this.broken,
    required this.ended,
  });

  /// Queues a message.
  final void Function(Uint8List message) send;

  /// Offers records, waiting its turn behind any other offer.
  final Future<Object?> Function(DocumentId document, List<OfferEntry> entries)
  offer;

  /// Whether the other peer is a member now.
  final bool Function() mayExchange;

  /// Hears of each way the app failed.
  final void Function(Object error, StackTrace stack) onAppError;

  /// Builds the exception that breaks the protocol.
  final Exception Function(String why) broken;

  /// Completes when the session ends.
  final Future<void> ended;
}

/// One connection's catching up, both ways: it pulls what this device is
/// missing, and answers the other side's pulls.
///
/// Each direction has at most one request waiting, so it holds at most one
/// page of notes and one version vector each way.
final class CatchUp {
  /// Starts summing up the notes of [engram] at once. [appTime] is how long
  /// the app has for each answer, or each item of a stream.
  CatchUp({
    required this._index,
    required this.engram,
    required this._link,
    this.appTime = const Duration(seconds: 10),
  }) {
    unawaited(_sendBuckets());
  }

  final NoteIndex _index;
  final CatchUpLink _link;

  /// The engram.
  final EnsembleId engram;

  /// How long the app has for each answer.
  final Duration appTime;

  final _result = Completer<CatchUpResult>();

  /// Completes once this device has pulled what it can on this connection.
  Future<CatchUpResult> get done => _result.future;

  List<Uint8List>? _ours;
  var _oursSent = false;
  final _theirs = Completer<List<Uint8List>>();

  var _ended = false;

  /// Stops it: the session has ended.
  void end() {
    _ended = true;
    _page?.completeError(const _Stopped());
    _page = null;
    _caughtUp?.completeError(const _Stopped());
    _caughtUp = null;
    _finish(complete: false);
  }

  // --- Our buckets -----------------------------------------------------

  Future<void> _sendBuckets() async {
    final hashes = await _sumUp();
    _ours = hashes;
    if (_ended) return;
    if (hashes == null || !_link.mayExchange()) {
      return _finish(complete: false);
    }
    final message = BytesBuilder(copy: false)..addByte(TransportType.buckets);
    hashes.forEach(message.add);
    _oursSent = true;
    _link.send(message.toBytes());
    unawaited(_pull());
  }

  /// Every bucket's hash: SHA-256 of a context string, then each note's ID
  /// and summary, in order of document ID; 32 zero bytes if it is empty.
  Future<List<Uint8List>?> _sumUp() async {
    final sinks = List<DartHashSink?>.filled(bucketCount, null);
    DocumentId? last;
    final notes = _timed(_index.summaries(engram));
    try {
      while (await notes.moveNext()) {
        final note = notes.current;
        if (_ended) return null;
        if (last != null &&
            compareBytes(last.bytes, note.document.bytes) >= 0) {
          throw StateError('Notes out of order of document ID.');
        }
        last = note.document;
        final sink = sinks[bucketOf(note.document)] ??=
            const DartSha256().newHashSink()..add(_bucketHashContext);
        sink
          ..add(note.document.bytes)
          ..add(note.heads);
      }
    } on Object catch (error, stack) {
      if (!_ended) _link.onAppError(error, stack);
      return null;
    } finally {
      notes.cancel();
    }
    return [
      for (final sink in sinks)
        if (sink == null)
          Uint8List(summaryLength)
        else
          Uint8List.fromList((sink..close()).hashBytes),
    ];
  }

  /// Reads [stream], each item of which must come within [appTime].
  _Timed<T> _timed<T>(Stream<T> stream) => _Timed(stream, appTime);

  // --- Messages from the other side --------------------------------------

  /// Takes one of the other side's messages of catching up.
  void handle(Uint8List message) {
    switch (message[0]) {
      case TransportType.buckets:
        _onBuckets(message);
      case TransportType.notesWanted:
        _onNotesWanted(message);
      case TransportType.notes:
        _onNotes(message);
      case TransportType.vector:
        _onVector(message);
      case TransportType.caughtUp:
        _onCaughtUp(message);
      default:
        throw _link.broken('An unknown message of catching up.');
    }
  }

  void _onBuckets(Uint8List message) {
    if (message.length != 1 + bucketCount * summaryLength) {
      throw _link.broken('Buckets of the wrong length.');
    }
    if (_theirs.isCompleted) throw _link.broken('Buckets twice.');
    _theirs.complete([
      for (var i = 0; i < bucketCount; i++)
        Uint8List.sublistView(
          message,
          1 + i * summaryLength,
          1 + (i + 1) * summaryLength,
        ),
    ]);
  }

  // --- Pulling what we are missing ----------------------------------------

  var _asked = 0;
  var _differing = 0;
  Completer<_Page>? _page;
  ({int bucket, DocumentId? after})? _pageAsked;
  Completer<void>? _caughtUp;
  DocumentId? _vectorAsked;

  Future<void> _pull() async {
    try {
      final theirs = await Future.any([
        _theirs.future,
        _link.ended.then((_) => null),
      ]);
      if (theirs == null || _ended) return _finish(complete: false);
      final ours = _ours!;
      final differing = [
        for (var b = 0; b < bucketCount; b++)
          if (compareBytes(ours[b], theirs[b]) != 0) b,
      ];
      _differing = differing.length;
      for (final bucket in differing) {
        DocumentId? after;
        while (true) {
          if (!_link.mayExchange()) return _finish(complete: false);
          final page = await _askNotes(bucket, after);
          final different = await _differentFrom(bucket, after, page.notes);
          if (different == null) return _finish(complete: false);
          for (final document in different) {
            if (!_link.mayExchange()) return _finish(complete: false);
            final vector = await _vectorOf(document);
            if (vector == null) return _finish(complete: false);
            await _askAfter(document, vector);
          }
          if (!page.more) break;
          after = page.notes.last.document;
        }
      }
      _finish(complete: true);
    } on _Stopped {
      _finish(complete: false);
    }
  }

  void _finish({required bool complete}) {
    if (_result.isCompleted) return;
    _result.complete((
      bucketsDiffering: _differing,
      notesAsked: _asked,
      complete: complete,
    ));
  }

  Future<_Page> _askNotes(int bucket, DocumentId? after) {
    final page = _page = Completer<_Page>();
    _pageAsked = (bucket: bucket, after: after);
    final message = Uint8List(19)
      ..[0] = TransportType.notesWanted
      ..[1] = bucket
      ..[2] = after == null ? 0 : 1;
    if (after != null) message.setAll(3, after.bytes);
    _link.send(message);
    return page.future;
  }

  /// Which of [theirs], the other side's notes in [bucket] after [after],
  /// this device holds differently or not at all; null if the app failed.
  Future<List<DocumentId>?> _differentFrom(
    int bucket,
    DocumentId? after,
    List<NoteSummary> theirs,
  ) async {
    if (theirs.isEmpty) return const [];
    final different = <DocumentId>[];
    final ours = _timed(_index.summaries(engram, bucket: bucket, after: after));
    try {
      NoteSummary? mine;
      var more = await ours.moveNext();
      mine = more ? ours.current : null;
      for (final note in theirs) {
        while (mine != null &&
            compareBytes(mine.document.bytes, note.document.bytes) < 0) {
          more = await ours.moveNext();
          mine = more ? ours.current : null;
        }
        if (mine == null ||
            mine.document != note.document ||
            compareBytes(mine.heads, note.heads) != 0) {
          different.add(note.document);
        }
      }
      return different;
    } on Object catch (error, stack) {
      if (!_ended) _link.onAppError(error, stack);
      return null;
    } finally {
      ours.cancel();
    }
  }

  /// This device's version vector of [document], at most
  /// [maxVectorWriters] of its latest writers; null if the app failed.
  Future<List<VersionEntry>?> _vectorOf(DocumentId document) async {
    try {
      final vector = await _index.versionOf(engram, document).timeout(appTime);
      if (vector.length <= maxVectorWriters) return vector;
      return (List.of(vector)..sort((a, b) => b.clock.compareTo(a.clock)))
          .take(maxVectorWriters)
          .toList();
    } on Object catch (error, stack) {
      if (!_ended) _link.onAppError(error, stack);
      return null;
    }
  }

  Future<void> _askAfter(DocumentId document, List<VersionEntry> vector) {
    final done = _caughtUp = Completer<void>();
    _vectorAsked = document;
    _asked++;
    final message = ByteData(19 + vector.length * 24)
      ..setUint8(0, TransportType.vector)
      ..setUint16(17, vector.length);
    final bytes = message.buffer.asUint8List()..setAll(1, document.bytes);
    for (var i = 0; i < vector.length; i++) {
      bytes
        ..setAll(19 + i * 24, vector[i].writer.toUint8List())
        ..setAll(35 + i * 24, vector[i].clock.toUint8List());
    }
    _link.send(bytes);
    return done.future;
  }

  void _onNotes(Uint8List message) {
    final page = _page;
    final asked = _pageAsked;
    if (page == null || asked == null) {
      throw _link.broken('Notes not asked for.');
    }
    if (message.length < 5) throw _link.broken('Notes too short.');
    final view = ByteData.sublistView(message);
    final more = message[2];
    final count = view.getUint16(3);
    if (message[1] != asked.bucket ||
        more > 1 ||
        count > maxNotesPerPage ||
        (more == 1 && count == 0) ||
        message.length != 5 + count * (DocumentId.length + summaryLength)) {
      throw _link.broken('Notes that are not what was asked for.');
    }
    final notes = <NoteSummary>[];
    var last = asked.after?.bytes;
    for (var i = 0; i < count; i++) {
      final at = 5 + i * (DocumentId.length + summaryLength);
      final document = DocumentId(
        Uint8List.sublistView(message, at, at + DocumentId.length),
      );
      if ((last != null && compareBytes(last, document.bytes) >= 0) ||
          bucketOf(document) != asked.bucket) {
        throw _link.broken('Notes out of order, or in another bucket.');
      }
      last = document.bytes;
      notes.add(
        NoteSummary(
          document,
          Uint8List.sublistView(
            message,
            at + DocumentId.length,
            at + DocumentId.length + summaryLength,
          ),
        ),
      );
    }
    _page = null;
    _pageAsked = null;
    page.complete(_Page(notes, more: more == 1));
  }

  void _onCaughtUp(Uint8List message) {
    final done = _caughtUp;
    final asked = _vectorAsked;
    if (message.length != 1 + DocumentId.length ||
        done == null ||
        asked == null ||
        DocumentId(Uint8List.sublistView(message, 1)) != asked) {
      throw _link.broken('Caught up on a note not asked about.');
    }
    _caughtUp = null;
    _vectorAsked = null;
    done.complete();
  }

  // --- Answering the other side's pulls ------------------------------------

  var _answering = false;

  void _startAnswering() {
    if (!_oursSent) throw _link.broken('A pull before our buckets.');
    if (_answering) throw _link.broken('A pull while another is answered.');
    _answering = true;
  }

  void _onNotesWanted(Uint8List message) {
    if (message.length != 19 || message[2] > 1) {
      throw _link.broken('A malformed ask for notes.');
    }
    final hasAfter = message[2] == 1;
    if (!hasAfter && message.skip(3).any((b) => b != 0)) {
      throw _link.broken('A malformed ask for notes.');
    }
    _startAnswering();
    final bucket = message[1];
    final after = hasAfter
        ? DocumentId(Uint8List.sublistView(message, 3))
        : null;
    unawaited(_answerNotes(bucket, after));
  }

  Future<void> _answerNotes(int bucket, DocumentId? after) async {
    final notes = <NoteSummary>[];
    var more = false;
    if (_link.mayExchange()) {
      final ours = _timed(
        _index.summaries(engram, bucket: bucket, after: after),
      );
      try {
        var last = after?.bytes;
        while (await ours.moveNext()) {
          final note = ours.current;
          if ((last != null && compareBytes(last, note.document.bytes) >= 0) ||
              bucketOf(note.document) != bucket) {
            throw StateError('Notes out of order, or in another bucket.');
          }
          last = note.document.bytes;
          if (notes.length == maxNotesPerPage) {
            more = true;
            break;
          }
          notes.add(note);
        }
      } on Object catch (error, stack) {
        // What was read stands; the rest of the bucket waits for the next
        // connection.
        if (!_ended) _link.onAppError(error, stack);
      } finally {
        ours.cancel();
      }
    }
    if (_ended) return;
    final message =
        ByteData(5 + notes.length * (DocumentId.length + summaryLength))
          ..setUint8(0, TransportType.notes)
          ..setUint8(1, bucket)
          ..setUint8(2, more ? 1 : 0)
          ..setUint16(3, notes.length);
    final bytes = message.buffer.asUint8List();
    for (var i = 0; i < notes.length; i++) {
      final at = 5 + i * (DocumentId.length + summaryLength);
      bytes
        ..setAll(at, notes[i].document.bytes)
        ..setAll(at + DocumentId.length, notes[i].heads);
    }
    _answering = false;
    _link.send(bytes);
  }

  void _onVector(Uint8List message) {
    if (message.length < 19) throw _link.broken('A vector too short.');
    final count = ByteData.sublistView(message).getUint16(17);
    if (count > maxVectorWriters || message.length != 19 + count * 24) {
      throw _link.broken('A vector of the wrong length.');
    }
    final document = DocumentId(Uint8List.sublistView(message, 1, 17));
    final vector = <VersionEntry>[];
    final writers = <PeerId>{};
    for (var i = 0; i < count; i++) {
      final at = 19 + i * 24;
      final writer = PeerId.fromUint8List(message, offset: at);
      if (!writers.add(writer)) throw _link.broken('A writer named twice.');
      vector.add((
        writer: writer,
        clock: HybridLogicalClock.fromUint8List(message, offset: at + 16),
      ));
    }
    _startAnswering();
    unawaited(_answerVector(document, vector));
  }

  Future<void> _answerVector(
    DocumentId document,
    List<VersionEntry> vector,
  ) async {
    if (_link.mayExchange()) {
      final edits = _timed(_index.editsAfter(engram, document, vector));
      try {
        final batch = <OfferEntry>[];
        while (await edits.moveNext()) {
          final entry = edits.current;
          batch.add(entry);
          if (batch.length == maxOfferEntries) {
            await _link.offer(document, List.of(batch));
            batch.clear();
          }
        }
        if (batch.isNotEmpty && !_ended && _link.mayExchange()) {
          await _link.offer(document, batch);
        }
      } on Object catch (error, stack) {
        if (_ended) return;
        // The offer refuses a peer no longer a member; anything else is the
        // app's.
        if (_link.mayExchange()) _link.onAppError(error, stack);
      } finally {
        edits.cancel();
      }
    }
    if (_ended) return;
    _answering = false;
    _link.send(
      Uint8List(1 + DocumentId.length)
        ..[0] = TransportType.caughtUp
        ..setAll(1, document.bytes),
    );
  }
}

/// Reads a stream of the app's, an item at a time, each within [_time]. A
/// deadline on each step, since `Stream.timeout` doesn't fire while an
/// `async*` stream waits inside itself.
final class _Timed<T> {
  _Timed(Stream<T> stream, this._time) : _items = StreamIterator(stream);

  final StreamIterator<T> _items;
  final Duration _time;

  /// Whether there is another item, within the time.
  Future<bool> moveNext() => _items.moveNext().timeout(
    _time,
    onTimeout: () =>
        throw TimeoutException('The app didn\'t answer in time.', _time),
  );

  /// The item [moveNext] found.
  T get current => _items.current;

  /// Stops reading. A stream stuck inside itself may never finish
  /// cancelling, so this doesn't wait.
  void cancel() => unawaited(_items.cancel().then((_) {}, onError: (_) {}));
}

final class _Page {
  const _Page(this.notes, {required this.more});
  final List<NoteSummary> notes;
  final bool more;
}

final class _Stopped implements Exception {
  const _Stopped();
}
