// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

import '../connection/byte_reader.dart';
import '../connection/connection.dart';
import '../connection/connection_policy.dart';
import '../connection/ensemble_id.dart';
import '../connection/message_channel.dart';
import '../crdt_types.dart';
import 'document_id.dart';
import 'catch_up.dart';
import 'engram_limits.dart';
import 'record_budget.dart';
import 'record_check.dart';
import 'file_transfer.dart';
import 'record_format.dart';
import 'record_transport.dart';

/// The app's records, as the transport reads and saves them. This package
/// stores nothing.
abstract interface class RecordStore {
  /// The bytes of the record of [edit] to [document], as sealed, in pieces
  /// of the app's choosing: read only as fast as they can be sent, so the
  /// whole record is never held.
  Stream<List<int>> openRecord(
    EnsembleId engram,
    DocumentId document,
    OperationId edit,
  );

  /// Stores [record], which [check] gave a verdict other than rejected or
  /// duplicate. The other peer is told it arrived only once this completes,
  /// within [RecordLimits.saveTime].
  Future<void> save(EnsembleId engram, RecordCheck check, Uint8List record);
}

/// The limits on moving records that a device may choose. Those that every
/// peer must share, such as [maxOfferEntries], are constants.
final class RecordLimits {
  /// The defaults are records-and-files.md's, question 8.
  const RecordLimits({
    this.saveTime = const Duration(seconds: 30),
    this.stallTime = const Duration(seconds: 10),
    this.slowTime = const Duration(seconds: 10),
    this.slowTimePerPiece = const Duration(seconds: 1),
    this.refusedRemembered = 1024,
    this.appTime = const Duration(seconds: 10),
    this.fileReadTime = const Duration(seconds: 5),
  });

  /// How long the app has to save a record.
  final Duration saveTime;

  /// How long a record may go without a piece arriving.
  final Duration stallTime;

  /// With [slowTimePerPiece], how long a whole record may take to arrive.
  final Duration slowTime;

  /// Added to [slowTime] for each 16 KiB of the record.
  final Duration slowTimePerPiece;

  /// How many records refused on a connection it remembers, so as not to
  /// offer them again. Past that the oldest is forgotten, and offered again
  /// at a cost of 60 bytes.
  final int refusedRemembered;

  /// How long the app has to answer each question of catching up, or to
  /// give each item a stream of them asks for.
  final Duration appTime;

  /// How long the app has to say whether it holds a file asked for, or to
  /// read its next piece: shorter than [stallTime], so the receiver hears
  /// why it stopped rather than giving up first.
  final Duration fileReadTime;
}

/// Why a session ended.
enum SessionEnd {
  /// This device closed it.
  closed,

  /// The connection closed or broke.
  lost,

  /// The other side broke the protocol.
  protocolBroken,

  /// The other side has another format, note limit or file cap.
  mismatch,

  /// The app's record couldn't be read.
  appFailed,
}

/// An offer couldn't finish: its session ended first.
final class SessionEnded implements Exception {
  /// For [reason].
  const SessionEnded(this.reason);

  /// How the session ended.
  final SessionEnd reason;

  @override
  String toString() => 'SessionEnded(${reason.name})';
}

/// Another device offered a version of an edit other than the one held: the
/// sign of a removed or misbehaving writer that 06 calls conflicting. Only a
/// warning, since an offer isn't signed; the record isn't fetched.
typedef OtherVersion = ({
  DocumentId document,
  OperationId edit,
  RecordHash offered,
  RecordHash held,
});

final class _Broken implements Exception {
  const _Broken(this.why);
  final String why;
}

typedef _Key = (DocumentId, OperationId);

typedef _Piece = ({_OurOffer offer, int bit, Uint8List message});

/// The most messages other than pieces waiting to be sent. An honest
/// exchange needs about a dozen: a hello, an offer, a want, and four grants
/// and four answers; a file adds at most six: an ask or a start, four grants
/// and a cancel. More means the other side isn't reading while it
/// sends, and breaks the protocol.
const maxQueued = 32;

/// The most offers waiting their turn on a session, the app's and those of
/// catching up together.
const maxOffersWaiting = 8;

/// Moves records over one connection, both ways: offers what the app gives
/// it, takes what the other side offers, and answers each record only once
/// the app has saved it.
///
/// It reads every message as it comes and never waits on the app to do so,
/// so pings flow however slow the app is; what it holds is bounded by the
/// protocol's windows and the shared [RecordBudget].
final class RecordSession {
  /// Runs over [channel], to [peer] in [engram], whose limits are
  /// [engramLimits]. [peer] names the other device in [budget], so its
  /// connections share one part of it.
  ///
  /// Records move only while [mayExchange] says so. [onOtherVersion] hears of
  /// each other version of an edit offered.
  ///
  /// With [notes], it also works out what each side is missing, and offers
  /// what the other side lacks: see [caughtUp]. With [files], it sends the
  /// files the other side asks for; it asks for files either way: see
  /// [fetchFile].
  ///
  /// An app runs sessions with [RecordSession.over], which checks that the
  /// other side is a member. This one takes any channel, for tests, and
  /// checks membership only through [mayExchange], which by default lets
  /// everyone through.
  RecordSession({
    required this._channel,
    required this.engram,
    required this._peer,
    required this.engramLimits,
    required this._checker,
    required this._store,
    required this._budget,
    required this._onAppError,
    this.limits = const RecordLimits(),
    bool Function()? mayExchange,
    this._onOtherVersion,
    NoteIndex? notes,
    FileStore? files,
  }) : _mayExchange = mayExchange ?? _always {
    if (notes != null) {
      _catchUp = CatchUp(
        index: notes,
        engram: engram,
        appTime: limits.appTime,
        link: CatchUpLink(
          send: _queue,
          // Catching up waits for each of its offers, so has at most one
          // waiting, and it must not be turned away for the app's.
          offer: (document, entries) =>
              _offer(document, entries, capped: false),
          mayExchange: _mayExchange,
          onAppError: _onAppError,
          broken: _Broken.new,
          ended: done,
          onOtherVersion: (seen) => _onOtherVersion?.call(seen),
        ),
      );
    }
    _files = FileTransfers(
      engram: engram,
      fileCap: engramLimits.fileCap,
      peer: _peer,
      budget: _budget,
      store: files,
      appTime: limits.appTime,
      readTime: limits.fileReadTime,
      stallTime: limits.stallTime,
      slowTime: limits.slowTime,
      slowTimePerPiece: limits.slowTimePerPiece,
      link: FileLink(
        send: _queue,
        poke: _poke,
        mayExchange: _mayExchange,
        onAppError: _onAppError,
        broken: _Broken.new,
        engramKey: (id) => _checker.engramKey(engram, id),
      ),
    );
    // Queued once everything it may end is made: a send can fail at once.
    final hello = ByteData(14)
      ..setUint8(0, TransportType.hello)
      ..setUint8(1, recordFormatVersion)
      ..setUint32(2, engramLimits.noteLimit);
    setUint64(hello, 6, engramLimits.fileCap);
    _queue(hello.buffer.asUint8List());
    unawaited(_read());
  }

  late final FileTransfers _files;

  /// Asks the other side for [want], and writes it through [target]:
  /// picking up after what the target holds, checking that, and checking
  /// the file whole against its SHA-256 once it has arrived.
  ///
  /// One file arrives at a time on a session; asking for a second while
  /// one does is a [StateError], and so is asking a peer that is no longer
  /// a member, or for a file under a key this device doesn't hold.
  Future<FileResult> fetchFile(FileWant want, FileTarget target) async {
    await Future.any([_helloSeen.future, done]);
    return _files.fetch(want, target);
  }

  CatchUp? _catchUp;

  /// Completes once this device has pulled what it was missing on this
  /// connection, or as much as it could; null without a [NoteIndex].
  ///
  /// It needs the other side's buckets, which a peer without a note index,
  /// or one whose app failed to sum up its notes, never sends; then it
  /// completes, incomplete, only when the session ends.
  Future<CatchUpResult>? get caughtUp => _catchUp?.done;

  /// Runs over [connection], while it is to a member: an invited peer is
  /// sent no records, and takes none.
  factory RecordSession.over(
    Connection connection, {
    required EngramLimits engramLimits,
    required RecordChecker checker,
    required RecordStore store,
    required RecordBudget budget,
    required void Function(Object error, StackTrace stack) onAppError,
    RecordLimits limits = const RecordLimits(),
    void Function(OtherVersion seen)? onOtherVersion,
    NoteIndex? notes,
    FileStore? files,
  }) {
    if (connection.standing != Standing.member) {
      throw ArgumentError.value(
        connection.standing,
        'connection',
        'must be to a member',
      );
    }
    return RecordSession(
      channel: connection,
      engram: connection.ensemble,
      peer: connection.remote,
      engramLimits: engramLimits,
      checker: checker,
      store: store,
      budget: budget,
      onAppError: onAppError,
      limits: limits,
      // Its standing can change while it stays open.
      mayExchange: () => connection.standing == Standing.member,
      onOtherVersion: onOtherVersion,
      notes: notes,
      files: files,
    );
  }

  static bool _always() => true;

  final MessageChannel _channel;
  final Object _peer;
  final RecordChecker _checker;
  final RecordStore _store;
  final RecordBudget _budget;
  final void Function(Object error, StackTrace stack) _onAppError;
  final bool Function() _mayExchange;
  final void Function(OtherVersion seen)? _onOtherVersion;

  /// The engram the records are in.
  final EnsembleId engram;

  /// Its limits, which the other side must share.
  final EngramLimits engramLimits;

  /// The limits applied.
  final RecordLimits limits;

  final _ended = Completer<SessionEnd>();
  final _helloSeen = Completer<void>();

  /// Completes with why the session ended.
  Future<SessionEnd> get done => _ended.future;

  /// Whether it has ended.
  bool get isEnded => _ended.isCompleted;

  /// Ends it, and closes the connection.
  void close() => _end(SessionEnd.closed);

  // --- Writing ---------------------------------------------------------

  final _control = Queue<Uint8List>();
  var _writing = false;
  Completer<void>? _wake;
  Future<_Piece?>? _piece;
  Future<FilePiece?>? _filePiece;

  // Whether a source of pieces had none when last asked; a poke asks again.
  // Each is asked with the count of pokes then, so one that answers "none"
  // after a poke is asked again.
  var _recordsIdle = false;
  var _filesIdle = false;
  var _pokes = 0;
  var _recordsAsked = 0;
  var _filesAsked = 0;

  // Whether a file's piece goes next, when both are ready, so neither
  // starves the other.
  var _fileTurn = false;

  void _queue(Uint8List message) {
    if (isEnded) return;
    if (_control.length >= maxQueued) return _end(SessionEnd.protocolBroken);
    _control.add(message);
    _poke();
  }

  void _poke() {
    _pokes++;
    _recordsIdle = false;
    _filesIdle = false;
    final wake = _wake;
    if (wake != null && !wake.isCompleted) wake.complete();
    unawaited(_pump());
  }

  // The one writer. Messages other than pieces go first, and never wait on
  // the app: while the next piece is being read from it, the writer still
  // sends whatever else is queued. Records' and files' pieces take turns.
  Future<void> _pump() async {
    if (_writing) return;
    _writing = true;
    try {
      while (!isEnded) {
        if (_control.isNotEmpty) {
          await _channel.send(_control.removeFirst());
          continue;
        }
        if (!_recordsIdle && _piece == null) {
          _recordsAsked = _pokes;
          _piece = _nextPiece();
        }
        if (!_filesIdle && _filePiece == null) {
          _filesAsked = _pokes;
          _filePiece = _files.nextPiece();
        }
        final record = _recordsIdle ? null : _piece;
        final file = _filesIdle ? null : _filePiece;
        if (record == null && file == null) break;
        final wake = _wake = Completer<void>();
        // While both have pieces coming, the one whose turn it is goes next,
        // so neither starves the other however quickly it reads.
        final takeFile = file != null && (record == null || _fileTurn);
        final ready = await Future.any([
          if (takeFile) file.then((_) => 2) else record!.then((_) => 1),
          wake.future.then((_) => 0),
        ]);
        _wake = null;
        if (ready == 1) {
          _piece = null;
          final next = await record!;
          if (isEnded) break;
          if (next == null) {
            _recordsIdle = _pokes == _recordsAsked;
            continue;
          }
          // Read before its record was dropped, or before a new offer was
          // queued ahead of it: a piece of a record answered is never sent.
          if (!identical(next.offer, _ours) ||
              next.offer.answered.contains(next.bit)) {
            continue;
          }
          _fileTurn = true;
          await _channel.send(next.message);
        } else if (ready == 2) {
          _filePiece = null;
          final next = await file!;
          if (isEnded) break;
          if (next == null) {
            _filesIdle = _pokes == _filesAsked;
            continue;
          }
          if (!_files.stillWanted(next)) continue;
          _fileTurn = false;
          await _channel.send(next.message);
        }
      }
    } on Object {
      _end(SessionEnd.lost);
    } finally {
      _writing = false;
    }
    // Poked while it was stopping.
    if (!isEnded && (_control.isNotEmpty || !_recordsIdle || !_filesIdle)) {
      unawaited(_pump());
    }
  }

  // --- Offering ----------------------------------------------------------

  _OurOffer? _ours;
  final _toSend = Queue<int>();
  _Sending? _sending;
  final _refused = <_Key>{};

  /// The offer whose turn ends last: each waits for the one before.
  Future<void> _lastTurn = Future.value();
  var _offersWaiting = 0;

  /// Offers [entries], records of edits to [document], and completes with
  /// what became of each, in order, once every one wanted is answered.
  ///
  /// One offer goes at a time, so each waits for those before it, its own
  /// and those of catching up; more than [maxOffersWaiting] waiting is a
  /// [StateError], and so is one to a peer no longer a member. Throws
  /// [SessionEnded] if the session ends first.
  Future<List<RecordAnswer>> offer(
    DocumentId document,
    List<OfferEntry> entries,
  ) => _offer(document, entries, capped: true);

  Future<List<RecordAnswer>> _offer(
    DocumentId document,
    List<OfferEntry> entries, {
    required bool capped,
  }) async {
    if (entries.isEmpty || entries.length > maxOfferEntries) {
      throw ArgumentError.value(
        entries.length,
        'entries',
        'must be from 1 to $maxOfferEntries',
      );
    }
    for (final entry in entries) {
      if (entry.length < 1 || entry.length > engramLimits.recordCap) {
        throw ArgumentError.value(
          entry.length,
          'entries',
          'a record must be from 1 to ${engramLimits.recordCap} bytes',
        );
      }
    }
    if (capped && _offersWaiting >= maxOffersWaiting) {
      throw StateError('Too many offers are waiting.');
    }
    final before = _lastTurn;
    final turn = Completer<void>();
    _lastTurn = turn.future;
    if (capped) _offersWaiting++;
    try {
      await before;
      if (capped) _offersWaiting--;
      return await _offerNow(document, entries);
    } finally {
      turn.complete();
    }
  }

  Future<List<RecordAnswer>> _offerNow(
    DocumentId document,
    List<OfferEntry> entries,
  ) async {
    if (isEnded) throw SessionEnded(await done);
    if (!_mayExchange()) {
      throw StateError('The other peer is not a member now.');
    }
    final offer = _ours = _OurOffer(document, entries);
    // Its error, if the session ends, is seen below or by nobody.
    offer.done.future.ignore();
    try {
      await Future.any([_helloSeen.future, done]);
      if (isEnded) throw SessionEnded(await done);
      for (var i = 0; i < entries.length; i++) {
        if (_refused.contains((document, entries[i].edit))) {
          offer.answers[i] = const Refused(Refusal.refusedBefore);
        }
      }
      offer.sent = [
        for (var i = 0; i < entries.length; i++)
          if (offer.answers[i] == null) i,
      ];
      if (offer.sent.isEmpty) return offer.result();
      final message = BytesBuilder(copy: false)
        ..addByte(TransportType.offer)
        ..add(document.bytes)
        ..addByte(offer.sent.length);
      for (final i in offer.sent) {
        final entry = entries[i];
        message
          ..add(entry.edit.toUint8List())
          ..add(entry.hash.bytes)
          ..add((ByteData(4)..setUint32(0, entry.length)).buffer.asUint8List());
      }
      _queue(message.toBytes());
      return await offer.done.future;
    } finally {
      if (identical(_ours, offer)) _ours = null;
    }
  }

  void _onWant(Uint8List message) {
    final offer = _ours;
    if (offer == null || offer.wantSeen || message.length != 9) {
      throw const _Broken('A want out of turn.');
    }
    offer.wantSeen = true;
    for (var bit = 0; bit < 64; bit++) {
      final wanted = message[1 + (bit >> 3)] & (1 << (bit & 7)) != 0;
      if (bit >= offer.sent.length) {
        if (wanted) throw const _Broken('A want for no entry.');
        continue;
      }
      final i = offer.sent[bit];
      if (wanted) {
        offer.wanted.add(bit);
      } else {
        offer.answers[i] = const NotWanted();
      }
    }
    offer.finishIfAnswered();
  }

  void _onGrant(Uint8List message) {
    final offer = _ours;
    if (offer == null || !offer.wantSeen || message.length != 2) {
      throw const _Broken('A grant out of turn.');
    }
    final bit = message[1];
    if (!offer.wanted.contains(bit) || offer.granted.contains(bit)) {
      throw const _Broken('A grant for an entry not wanted, or granted.');
    }
    if (offer.granted.length - offer.answered.length >= maxUnanswered) {
      throw const _Broken('More than $maxUnanswered grants unanswered.');
    }
    offer.granted.add(bit);
    _toSend.add(bit);
    _poke();
  }

  // The next piece of the record being sent, opening the next granted one
  // when the last is done; null when there is nothing to send.
  Future<_Piece?> _nextPiece() async {
    while (true) {
      final offer = _ours;
      // Nothing more for a peer no longer a member, even of records it was
      // granted: it drops them as stalled.
      if (offer == null || isEnded || !_mayExchange()) return null;
      var sending = _sending;
      if (sending == null) {
        if (_toSend.isEmpty) return null;
        final bit = _toSend.removeFirst();
        final entry = offer.entries[offer.sent[bit]];
        final Stream<List<int>> bytes;
        try {
          bytes = _store.openRecord(engram, offer.document, entry.edit);
        } on Object catch (error, stack) {
          _onAppError(error, stack);
          _end(SessionEnd.appFailed);
          return null;
        }
        sending = _sending = _Sending(bit, ByteReader(bytes), entry.length);
      }
      final take = sending.left < maxPieceData ? sending.left : maxPieceData;
      final data = await sending.reader.read(take);
      if (isEnded) return null;
      // Dropped by the receiver while it was being read: on to the next.
      if (sending.dropped) continue;
      if (data == null) {
        _onAppError(
          StateError(
            'The record of ${offer.entries[offer.sent[sending.bit]].edit}'
            ' ended before its length.',
          ),
          StackTrace.current,
        );
        _end(SessionEnd.appFailed);
        return null;
      }
      sending.left -= take;
      if (sending.left == 0) {
        _sending = null;
        offer.sentWhole.add(sending.bit);
        unawaited(sending.reader.cancel());
      }
      return (
        offer: offer,
        bit: sending.bit,
        message:
            (BytesBuilder(copy: false)
                  ..addByte(TransportType.piece)
                  ..addByte(sending.bit)
                  ..add(data))
                .toBytes(),
      );
    }
  }

  void _onAnswer(Uint8List message) {
    final offer = _ours;
    if (offer == null || message.length != 4) {
      throw const _Broken('An answer out of turn.');
    }
    final bit = message[1];
    final answer = decodeAnswer(message[2], message[3]);
    if (answer == null) throw const _Broken('An answer with no meaning.');
    final stalled = answer == const Refused(Refusal.stalled);
    // A record is answered once it has all arrived, unless the receiver
    // dropped it on the way.
    if (!(stalled ? offer.granted : offer.sentWhole).contains(bit) ||
        offer.answered.contains(bit)) {
      throw const _Broken('An answer for a record not sent, or answered.');
    }
    if (stalled && !offer.sentWhole.contains(bit)) _stopSending(bit);
    offer.answered.add(bit);
    final i = offer.sent[bit];
    offer.answers[i] = answer;
    if (answer is Refused) _remember((offer.document, offer.entries[i].edit));
    offer.finishIfAnswered();
  }

  void _stopSending(int bit) {
    final sending = _sending;
    if (sending != null && sending.bit == bit) {
      sending.dropped = true;
      _sending = null;
      unawaited(sending.reader.cancel());
    } else {
      _toSend.remove(bit);
    }
  }

  void _remember(_Key key) {
    _refused.add(key);
    if (_refused.length > limits.refusedRemembered) {
      _refused.remove(_refused.first);
    }
  }

  // --- Receiving ---------------------------------------------------------

  _TheirOffer? _theirs;
  final _reserved = <int, int>{};
  final _claimed = <int, Object>{};
  final _arrived = <int>{};
  final _ignoring = <int, int>{};
  Timer? _stall;
  Timer? _slow;
  Future<void> _saving = Future.value();

  void _onOffer(Uint8List message) {
    if (_theirs != null) throw const _Broken('An offer while one is open.');
    if (message.length < 18) throw const _Broken('A short offer.');
    final count = message[17];
    if (count < 1 ||
        count > maxOfferEntries ||
        message.length != 18 + count * offerEntryLength) {
      throw const _Broken('An offer of the wrong size.');
    }
    final document = DocumentId(Uint8List.sublistView(message, 1, 17));
    final entries = <OfferEntry>[
      for (var i = 0; i < count; i++)
        _entryAt(message, 18 + i * offerEntryLength),
    ];
    // Both sides have the same limits, so an honest sender never offers a
    // record its receiver must refuse for its size.
    if (entries.any((e) => e.length < 1 || e.length > engramLimits.recordCap)) {
      throw const _Broken('An offer of a record no engram here allows.');
    }
    // Pieces of a record dropped from the last offer can't follow this one.
    _ignoring.clear();
    final offer = _theirs = _TheirOffer(document, entries);
    unawaited(_choose(offer));
  }

  OfferEntry _entryAt(Uint8List message, int at) => (
    edit: OperationId.fromUint8List(message, offset: at),
    hash: RecordHash(
      Uint8List.sublistView(message, at + 24, at + 24 + RecordHash.length),
    ),
    length: ByteData.sublistView(message, at + 56, at + 60).getUint32(0),
  );

  Object _keyOf(_TheirOffer offer, int i) =>
      (engram, offer.document, offer.entries[i].edit);

  // Works out which entries to want: those the app doesn't hold, named once,
  // and small enough to take. One another connection is bringing is waited
  // for: it may never come, if that side offered a made-up record.
  Future<void> _choose(_TheirOffer offer) async {
    final seen = <OperationId>{};
    final candidates = <int>[
      if (_mayExchange())
        for (var i = 0; i < offer.entries.length; i++)
          if (seen.add(offer.entries[i].edit) &&
              _budget.fits(offer.entries[i].length))
            i,
    ];
    var wanted = await _notHeld(offer, candidates);
    if (isEnded) return;
    final blocked = _claimFree(offer, wanted);
    if (blocked.isNotEmpty) {
      // On its way from another connection: waited for, but no longer than
      // a record may go without a piece. A made-up offer then delays a
      // record, never withholds it.
      await _waitForClaims(offer, blocked);
      if (isEnded) return;
      final still = (await _notHeld(offer, blocked)).toSet();
      if (isEnded) return;
      for (final i in blocked) {
        if (still.contains(i)) continue;
        if (_claimed.remove(i) case final key?) _budget.unclaim(key);
      }
      wanted = [
        for (final i in wanted)
          if (!blocked.contains(i) || still.contains(i)) i,
      ];
    }
    final bits = Uint8List(9)..[0] = TransportType.want;
    for (final i in wanted) {
      bits[1 + (i >> 3)] |= 1 << (i & 7);
    }
    offer.wanted.addAll(wanted);
    _queue(bits);
    if (wanted.isEmpty) {
      if (identical(_theirs, offer)) _theirs = null;
    } else {
      _grantMore();
    }
  }

  /// Claims each of [wanted] no other connection is bringing, and gives
  /// the rest. Claims are noted at once, so the session's end frees them.
  List<int> _claimFree(_TheirOffer offer, Iterable<int> wanted) {
    final blocked = <int>[];
    for (final i in wanted) {
      final key = _keyOf(offer, i);
      if (_budget.claim(key)) {
        _claimed[i] = key;
      } else {
        blocked.add(i);
      }
    }
    return blocked;
  }

  /// Waits for each of [blocked] to be claimed here, for at most
  /// [RecordLimits.stallTime], or until the session ends. Those still
  /// claimed elsewhere then are wanted anyway, unclaimed.
  Future<void> _waitForClaims(_TheirOffer offer, List<int> blocked) async {
    var left = [...blocked];
    var late = false;
    Completer<void>? wake;
    void retry() {
      if (wake case final waiting? when !waiting.isCompleted) {
        waiting.complete();
      }
    }

    final giveUp = Timer(limits.stallTime, () {
      late = true;
      retry();
    });
    try {
      while (left.isNotEmpty && !late && !isEnded) {
        final waiting = wake = Completer<void>();
        _budget.whenFreed(retry);
        await Future.any([waiting.future, done]);
        _budget.stopWaiting(retry);
        if (isEnded) return;
        // A failed claim frees nothing, so waking others can't go round.
        left = _claimFree(offer, left);
      }
    } finally {
      giveUp.cancel();
      _budget.stopWaiting(retry);
    }
  }

  /// Which of [candidates] the app doesn't hold. Tells of another version
  /// held.
  Future<List<int>> _notHeld(_TheirOffer offer, List<int> candidates) async {
    final wanted = <int>[];
    if (candidates.isNotEmpty) {
      try {
        final held = await _checker.held(engram, offer.document, [
          for (final i in candidates) offer.entries[i].edit,
        ]);
        for (var k = 0; k < candidates.length; k++) {
          final entry = offer.entries[candidates[k]];
          final mine = held[k];
          if (mine == null) {
            wanted.add(candidates[k]);
          } else if (mine != entry.hash) {
            _tellOtherVersion((
              document: offer.document,
              edit: entry.edit,
              offered: entry.hash,
              held: mine,
            ));
          }
        }
      } on RecordCheckUnanswered {
        // Nothing wanted this time; the next comparison offers them again.
        return const [];
      }
    }
    return wanted;
  }

  void _tellOtherVersion(OtherVersion seen) {
    try {
      _onOtherVersion?.call(seen);
    } on Object catch (error, stack) {
      _onAppError(error, stack);
    }
  }

  void _grantMore() {
    final offer = _theirs;
    if (offer == null || isEnded) return;
    while (offer.nextGrant < offer.wanted.length &&
        offer.unanswered < maxUnanswered) {
      final i = offer.wanted[offer.nextGrant];
      final length = offer.entries[i].length;
      if (!_budget.reserve(_peer, length)) {
        _budget.whenFreed(_grantMore);
        return;
      }
      _reserved[i] = length;
      offer.nextGrant++;
      offer.unanswered++;
      offer.arriving.add(i);
      _queue(Uint8List.fromList([TransportType.grant, i]));
      if (offer.arriving.length == 1) _startClocks(offer);
    }
  }

  // The clocks for the record now arriving: one for a gap between pieces,
  // one for the whole. Either drops that record alone.
  void _startClocks(_TheirOffer offer) {
    _stall?.cancel();
    _slow?.cancel();
    if (offer.arriving.isEmpty) return;
    final i = offer.arriving.first;
    final length = offer.entries[i].length;
    _stall = Timer(limits.stallTime, () => _drop(offer, i));
    _slow = Timer(
      limits.slowTime + limits.slowTimePerPiece * ((length + 16383) >> 14),
      () => _drop(offer, i),
    );
  }

  void _drop(_TheirOffer offer, int i) {
    if (isEnded ||
        !identical(_theirs, offer) ||
        offer.arriving.isEmpty ||
        offer.arriving.first != i) {
      return;
    }
    offer.arriving.removeFirst();
    // Its pieces may still be on the way: they are let through and thrown
    // away, but no more than it had left.
    _ignoring[i] = offer.entries[i].length - offer.received;
    offer
      ..buffer = null
      ..received = 0;
    _free(i);
    _startClocks(offer);
    _answer(offer, i, const Refused(Refusal.stalled));
  }

  void _free(int i) {
    if (_reserved.remove(i) case final bytes?) _budget.release(_peer, bytes);
    if (_claimed.remove(i) case final key?) _budget.unclaim(key);
    _arrived.remove(i);
  }

  void _onPiece(Uint8List message) {
    if (message.length < 3) throw const _Broken('An empty piece.');
    final bit = message[1];
    final data = Uint8List.sublistView(message, 2);
    if (_ignoring[bit] case final left?) {
      if (data.length > left) throw const _Broken('A dropped record ran on.');
      _ignoring[bit] = left - data.length;
      return;
    }
    final offer = _theirs;
    if (offer == null ||
        offer.arriving.isEmpty ||
        bit != offer.arriving.first) {
      throw const _Broken('A piece not granted, or out of order.');
    }
    final length = offer.entries[bit].length;
    final record = offer.buffer ??= Uint8List(length);
    if (offer.received + data.length > length) {
      throw const _Broken('A record longer than offered.');
    }
    record.setRange(offer.received, offer.received + data.length, data);
    offer.received += data.length;
    _stall?.cancel();
    _stall = Timer(limits.stallTime, () => _drop(offer, bit));
    if (offer.received < length) return;
    offer
      ..arriving.removeFirst()
      ..buffer = null
      ..received = 0;
    _arrived.add(bit);
    _startClocks(offer);
    // One at a time, in the order they arrived: they come in dependency
    // order, and each must be saved before the next is checked against it.
    _saving = _saving
        .then((_) => _checkAndSave(offer, bit, record))
        .then(
          (_) {},
          onError: (Object error, StackTrace stack) {
            // Never meant to happen: checking and saving catch what they know
            // of. Anything else ends the session, rather than leave every record
            // after it unchecked.
            // Ended first, in case the app's handler throws too.
            _end(SessionEnd.appFailed);
            _onAppError(error, stack);
          },
        );
  }

  Future<void> _checkAndSave(_TheirOffer offer, int i, Uint8List record) async {
    final entry = offer.entries[i];
    final key = _keyOf(offer, i);
    await _budget.checkTurn(key);
    RecordAnswer answer = const Refused(Refusal.notSaved);
    Future<void>? stillSaving;
    try {
      (answer, stillSaving) = await _verdictOn(offer, entry, record);
    } finally {
      // Held until now, even if the session ended meanwhile.
      if (stillSaving == null) {
        _free(i);
        _budget.checkDone(key);
      } else {
        _freeOnceSaved(i, stillSaving, () => _budget.checkDone(key));
      }
    }
    _answer(offer, i, answer);
  }

  /// Frees place [i] for the next record at once, but keeps its bytes in the
  /// budget until [saving] ends: a save that timed out may still hold the
  /// record, and a peer could otherwise send records faster than the app
  /// lets them go.
  void _freeOnceSaved(int i, Future<void> saving, void Function() saved) {
    final bytes = _reserved.remove(i);
    final key = _claimed.remove(i);
    _arrived.remove(i);
    void release() {
      if (bytes != null) _budget.release(_peer, bytes);
      if (key != null) _budget.unclaim(key);
      saved();
    }

    saving.then(
      (_) => release(),
      onError: (Object error, StackTrace stack) {
        release();
        _onAppError(error, stack);
      },
    );
  }

  void _answer(_TheirOffer offer, int i, RecordAnswer answer) {
    if (isEnded) return;
    final (outcome, reason) = encodeAnswer(answer);
    _queue(Uint8List.fromList([TransportType.answer, i, outcome, reason]));
    offer
      ..unanswered -= 1
      ..answeredCount += 1;
    if (offer.answeredCount == offer.wanted.length) {
      if (identical(_theirs, offer)) _theirs = null;
    } else {
      _grantMore();
    }
  }

  /// The answer for [record], and the app's save if it took too long and
  /// hasn't ended yet.
  Future<(RecordAnswer, Future<void>?)> _verdictOn(
    _TheirOffer offer,
    OfferEntry entry,
    Uint8List record,
  ) async {
    // From a peer no longer a member, even if granted before, or arrived
    // before the session ended: the app may think it gone.
    if (isEnded || !_mayExchange()) {
      return (const Refused(Refusal.notSaved), null);
    }
    final RecordCheck check;
    try {
      check = await _checker.check(
        record,
        engram: engram,
        engramLimits: engramLimits,
      );
    } on RecordCheckUnanswered {
      return (const Refused(Refusal.unanswered), null);
    }
    if (check.verdict == Verdict.rejected) {
      return (Refused(Refusal.rejected, check.reason), null);
    }
    final header = check.header!;
    if (header.edit != entry.edit ||
        header.document != offer.document ||
        check.hash != entry.hash) {
      return (const Refused(Refusal.notAsOffered), null);
    }
    if (check.verdict == Verdict.duplicate) {
      return (Stored(check.verdict, check.reason), null);
    }
    // Either may have changed while it was checked.
    if (isEnded || !_mayExchange()) {
      return (const Refused(Refusal.notSaved), null);
    }
    final Future<void> saving;
    try {
      saving = _store.save(engram, check, record);
    } on Object catch (error, stack) {
      _onAppError(error, stack);
      return (const Refused(Refusal.notSaved), null);
    }
    try {
      await saving.timeout(limits.saveTime);
    } on TimeoutException {
      return (const Refused(Refusal.notSaved), saving);
    } on Object catch (error, stack) {
      _onAppError(error, stack);
      return (const Refused(Refusal.notSaved), null);
    }
    return (Stored(check.verdict, check.reason), null);
  }

  // --- Reading -----------------------------------------------------------

  Future<void> _read() async {
    while (!isEnded) {
      final Uint8List? message;
      try {
        message = await _channel.receive();
      } on Object {
        return _end(SessionEnd.lost);
      }
      if (isEnded) return;
      if (message == null) return _end(SessionEnd.lost);
      try {
        _handle(message);
      } on _Broken {
        return _end(SessionEnd.protocolBroken);
      }
    }
  }

  void _handle(Uint8List message) {
    if (message.isEmpty) throw const _Broken('An empty message.');
    if (!_helloSeen.isCompleted) {
      if (message[0] != TransportType.hello || message.length != 14) {
        throw const _Broken('Something before hello.');
      }
      final hello = ByteData.sublistView(message);
      final fileCap = getUint64(hello, 6);
      if (hello.getUint8(1) != recordFormatVersion ||
          hello.getUint32(2) != engramLimits.noteLimit ||
          fileCap != engramLimits.fileCap) {
        return _end(SessionEnd.mismatch);
      }
      _helloSeen.complete();
      return;
    }
    switch (message[0]) {
      case TransportType.offer:
        _onOffer(message);
      case TransportType.want:
        _onWant(message);
      case TransportType.grant:
        _onGrant(message);
      case TransportType.piece:
        _onPiece(message);
      case TransportType.answer:
        _onAnswer(message);
      case >= TransportType.fileWanted && <= TransportType.filePiece:
      case >= TransportType.fileGrant && <= TransportType.fileFailed:
        _files.handle(message);
      case >= TransportType.buckets && <= TransportType.offerThese:
        if (_catchUp case final catchUp?) {
          catchUp.handle(message);
        } else if (message[0] != TransportType.buckets) {
          // Every pull follows our buckets, which we never send.
          throw const _Broken('A pull, unasked.');
        }
      default:
        throw const _Broken('An unknown message, or hello twice.');
    }
  }

  void _end(SessionEnd reason) {
    if (isEnded) return;
    _ended.complete(reason);
    _stall?.cancel();
    _slow?.cancel();
    _budget.stopWaiting(_grantMore);
    // What hasn't all arrived is freed now; a record being checked or saved
    // stays counted until that finishes.
    for (final i in {..._reserved.keys, ..._claimed.keys}) {
      if (!_arrived.contains(i)) _free(i);
    }
    _control.clear();
    _toSend.clear();
    if (_sending case final sending?) {
      sending.dropped = true;
      unawaited(sending.reader.cancel());
    }
    _sending = null;
    _ours?.done.completeErrorIfOpen(SessionEnded(reason));
    _catchUp?.end();
    _files.end();
    final wake = _wake;
    if (wake != null && !wake.isCompleted) wake.complete();
    _channel.close();
  }
}

final class _OurOffer {
  _OurOffer(this.document, this.entries)
    : answers = List.filled(entries.length, null);

  final DocumentId document;
  final List<OfferEntry> entries;
  final List<RecordAnswer?> answers;
  final done = Completer<List<RecordAnswer>>();

  /// The entries sent in the offer, by their place in it.
  var sent = <int>[];
  var wantSeen = false;
  final wanted = <int>{};
  final granted = <int>{};
  final sentWhole = <int>{};
  final answered = <int>{};

  List<RecordAnswer> result() => [for (final a in answers) a!];

  void finishIfAnswered() {
    if (answers.every((a) => a != null) && !done.isCompleted) {
      done.complete(result());
    }
  }
}

final class _TheirOffer {
  _TheirOffer(this.document, this.entries);

  final DocumentId document;
  final List<OfferEntry> entries;
  final wanted = <int>[];
  var nextGrant = 0;
  var unanswered = 0;
  var answeredCount = 0;

  /// Granted and not yet arrived, in the order they will.
  final arriving = Queue<int>();
  Uint8List? buffer;
  var received = 0;
}

final class _Sending {
  _Sending(this.bit, this.reader, this.left);

  final int bit;
  final ByteReader reader;
  int left;
  var dropped = false;
}

extension on Completer<List<RecordAnswer>> {
  void completeErrorIfOpen(Object error) {
    if (!isCompleted) completeError(error);
  }
}
