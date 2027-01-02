// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

/// Moving a file's bytes over a connection (records-and-files.md,
/// question 7), sealed in pieces as `file_seal.dart` does.
///
/// The app asks for a file once it has accepted the record naming it. The
/// receiver asks; the sender says whether it holds the file and, if so,
/// gives the salt; the receiver grants pieces, at most [maxFileGrants]
/// ahead, each only once the one before it is written; and the sender sends
/// them in order. Each direction carries one file at a time.
library;

import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

import 'package:cryptography/dart.dart';

import '../connection/byte_reader.dart';
import '../connection/ensemble_id.dart';
import 'file_seal.dart';
import 'record_budget.dart';
import 'record_keys.dart';
import 'record_transport.dart';

/// The most pieces of a file granted and not yet written, in each
/// direction.
const maxFileGrants = 4;

/// The bytes of an ask for a file: type, transfer, key ID, name, size,
/// first piece.
const _wantedLength = 1 + 1 + KeyId.length + FileName.length + 8 + 4;

/// A file the app wants: under which engram key it is named and sealed,
/// its SHA-256 and its size, as the record naming it says.
typedef FileWant = ({KeyId key, List<int> sha256, int size});

/// The app's files, as a sender reads them. This package stores nothing.
abstract interface class FileStore {
  /// The size of the file called [name] under the key [key], or null if the
  /// app doesn't hold it whole. The app names its files with [fileName].
  Future<int?> fileSize(EnsembleId engram, KeyId key, FileName name);

  /// The bytes of the file called [name] from [offset] on, in pieces of the
  /// app's choosing: read only as fast as they can be sent.
  Stream<List<int>> openFile(
    EnsembleId engram,
    KeyId key,
    FileName name,
    int offset,
  );
}

/// Where a file arriving goes: the app's, one for each file asked for.
abstract interface class FileTarget {
  /// How many bytes of the file the app holds already, from a transfer
  /// that broke.
  int get held;

  /// The first [length] bytes held, which the package hashes as they pass
  /// before asking for the rest.
  Stream<List<int>> readHeld(int length);

  /// A sink to write the rest to, keeping the first [keep] bytes held and
  /// dropping any after them.
  Future<FileSink> openAt(int keep);
}

/// Takes a file's bytes as they arrive, one piece at a time: the next is
/// written only once [add] completes, so the app sets the pace.
abstract interface class FileSink {
  /// Writes [bytes] after those before.
  Future<void> add(Uint8List bytes);

  /// Ends writing, keeping what was written: the file whole, or the part
  /// of it to pick up from.
  Future<void> close();
}

/// What became of a file asked for.
enum FileOutcome {
  /// It all arrived, and its SHA-256 is the one asked for.
  arrived,

  /// It all arrived, and its SHA-256 isn't the one asked for. Every piece
  /// opened, so a member sent it: the app decides what to keep.
  differs,

  /// The other side doesn't hold it, under that key, at that size.
  notHeld,

  /// It stopped arriving, or arrived too slowly.
  stalled,

  /// A piece didn't open: sealed under another key, or changed on the way.
  /// The connection stays up.
  badPiece,

  /// The other side couldn't read it.
  senderFailed,

  /// The app failed to read what it held, or to write.
  appFailed,

  /// Four files are arriving already, one from this peer, or this one from
  /// another.
  busy,

  /// The session ended.
  ended,
}

/// What became of a file asked for, and how many bytes of it the app now
/// holds: the file whole, or the part to pick up from.
typedef FileResult = ({FileOutcome outcome, int kept});

/// What file transfers need of their session.
final class FileLink {
  /// Links a transfer to its session.
  const FileLink({
    required this.send,
    required this.poke,
    required this.mayExchange,
    required this.onAppError,
    required this.broken,
    required this.engramKey,
  });

  /// Queues a message other than a piece.
  final void Function(Uint8List message) send;

  /// Tells the writer a piece may be ready.
  final void Function() poke;

  /// Whether the other side is a member now.
  final bool Function() mayExchange;

  /// Hears of the app's failures.
  final void Function(Object error, StackTrace stack) onAppError;

  /// An error that breaks the protocol, to throw.
  final Exception Function(String why) broken;

  /// The engram key known as an ID, or null if this device doesn't hold it.
  final Future<EngramKey?> Function(KeyId id) engramKey;
}

/// A sealed piece ready to send, and the file it is of: one cancelled
/// before it is sent is dropped.
typedef FilePiece = ({Object of, Uint8List message});

/// Moves files over one connection, both ways.
final class FileTransfers {
  /// For [engram], whose file cap is [fileCap], to [peer], which names the
  /// other device in [budget]; [store] serves files, or none if null.
  FileTransfers({
    required this.engram,
    required this.fileCap,
    required this._peer,
    required this._budget,
    required this._store,
    required this._link,
    required this.appTime,
    required this.readTime,
    required this.stallTime,
    required this.slowTime,
    required this.slowTimePerPiece,
  });

  /// The engram the files are in.
  final EnsembleId engram;

  /// The largest file the engram allows.
  final int fileCap;

  /// How long the app has to write a piece, or to read what it held.
  final Duration appTime;

  /// How long the app has to say whether it holds a file, or to read the
  /// next piece: shorter than [stallTime], so the receiver hears the reason.
  final Duration readTime;

  /// How long a file granted pieces may go without one arriving.
  final Duration stallTime;

  /// With [slowTimePerPiece] for each 16 KiB still to come, how long the
  /// rest of a file may take to arrive, counting only while a piece is owed:
  /// a member can't hold a place by sending slowly.
  final Duration slowTime;

  /// Added to [slowTime] for each 16 KiB of the file still to come.
  final Duration slowTimePerPiece;

  final Object _peer;
  final RecordBudget _budget;
  final FileStore? _store;
  final FileLink _link;
  var _ended = false;

  /// Handles a file message, of type 7, 8, 9, 20, 21 or 22.
  void handle(Uint8List message) {
    switch (message[0]) {
      case TransportType.fileWanted:
        _onWanted(message);
      case TransportType.fileStart:
        _onStart(message);
      case TransportType.filePiece:
        _onPiece(message);
      case TransportType.fileGrant:
        _onGrant(message);
      case TransportType.fileCancel:
        _onCancel(message);
      case TransportType.fileFailed:
        _onFailed(message);
    }
  }

  /// Stops everything: the session ended.
  void end() {
    if (_ended) return;
    _ended = true;
    if (_fetch case final fetch?) unawaited(_finish(fetch, FileOutcome.ended));
    if (_serve case final serve?) _stopServing(serve);
    _waitingWant = null;
  }

  // --- Receiving ---------------------------------------------------------

  _Fetch? _fetch;
  var _fetching = false;
  var _nextTag = 0;

  // What a transfer this side cancelled may still send: its start, the
  // pieces it was granted, and its failure.
  int? _staleTag;
  var _staleStart = false;
  var _stalePieces = 0;
  var _staleFailed = false;

  /// Asks for [want], to be written through [target]; one file at a time on
  /// a connection, while the other side is a member.
  Future<FileResult> fetch(FileWant want, FileTarget target) async {
    if (want.size < 0 || want.size > fileCap) {
      throw ArgumentError.value(
        want.size,
        'want',
        'a file must be from 0 to $fileCap bytes',
      );
    }
    if (want.sha256.length != 32) {
      throw ArgumentError.value(want.sha256.length, 'want', 'a SHA-256 of 32');
    }
    if (_fetching) throw StateError('A file is already arriving.');
    if (_ended) return (outcome: FileOutcome.ended, kept: 0);
    if (!_link.mayExchange()) {
      throw StateError('The other peer is not a member now.');
    }
    _fetching = true;
    Object? claimed;
    try {
      final key = await _link.engramKey(want.key);
      if (key == null) throw StateError('No engram key ${want.key}.');
      final name = await fileName(key, want.sha256);
      if (_ended) return (outcome: FileOutcome.ended, kept: 0);
      final file = (engram, name);
      if (!_budget.claimFile(_peer, file)) {
        return (outcome: FileOutcome.busy, kept: 0);
      }
      claimed = file;
      final fetch = _fetch = _Fetch(
        tag: _nextTag,
        want: want,
        key: key,
        name: name,
        target: target,
      );
      _nextTag = (_nextTag + 1) & 0xff;
      unawaited(_begin(fetch));
      return await fetch.result.future;
    } finally {
      if (claimed != null) _budget.releaseFile(_peer, claimed);
      _fetch = null;
      _fetching = false;
    }
  }

  Future<void> _begin(_Fetch fetch) async {
    final size = fetch.want.size;
    final int held;
    try {
      held = fetch.target.held;
    } on Object catch (error, stack) {
      _link.onAppError(error, stack);
      return _finish(fetch, FileOutcome.appFailed);
    }
    // Picks up where it stopped, or at the last piece boundary before; a
    // part longer than the file can't be of it.
    final int keep;
    if (held < 0 || held > size) {
      keep = 0;
    } else if (pieceAfter(held, size) != null) {
      keep = held;
    } else {
      keep = held - held % filePiece;
    }
    fetch
      ..keep = keep
      // Untouched until the sink opens.
      ..kept = held < 0 ? 0 : held;
    final from = pieceAfter(keep, size)!;
    if (from == pieceCount(size)) {
      // Held whole: only to be checked.
      if (!await _hashHeld(fetch)) return;
      return _finishWhole(fetch);
    }
    fetch.next = from;
    fetch.granted = from;
    fetch.received = from;
    final message = ByteData(_wantedLength)
      ..setUint8(0, TransportType.fileWanted)
      ..setUint8(1, fetch.tag);
    final bytes = message.buffer.asUint8List()
      ..setAll(2, fetch.want.key.bytes)
      ..setAll(2 + KeyId.length, fetch.name.bytes);
    setUint64(message, 2 + KeyId.length + FileName.length, size);
    message.setUint32(2 + KeyId.length + FileName.length + 8, from);
    fetch.asked = true;
    _link.send(bytes);
    _stallClock(fetch);
  }

  // Hashes the part held, as it passes; false if the app failed.
  Future<bool> _hashHeld(_Fetch fetch) async {
    if (fetch.keep == 0) return true;
    ByteReader? reader;
    try {
      reader = ByteReader(fetch.target.readHeld(fetch.keep));
      var left = fetch.keep;
      while (left > 0) {
        final take = left < filePiece ? left : filePiece;
        final bytes = await reader.read(take).timeout(appTime);
        if (fetch.finished) return false;
        if (bytes == null) {
          throw StateError('The file held ended before ${fetch.keep} bytes.');
        }
        fetch.hash.add(bytes);
        left -= take;
      }
      return true;
    } on Object catch (error, stack) {
      if (fetch.finished) return false;
      _link.onAppError(error, stack);
      await _finish(fetch, FileOutcome.appFailed, cancel: fetch.started);
      return false;
    } finally {
      unawaited(reader?.cancel());
    }
  }

  void _onStart(Uint8List message) {
    if (message.length < 3) throw _link.broken('A short file start.');
    final tag = message[1];
    final fetch = _fetch;
    if (fetch == null ||
        fetch.finished ||
        tag != fetch.tag ||
        !fetch.asked ||
        fetch.started) {
      if (tag == _staleTag && _staleStart) {
        _staleStart = false;
        return;
      }
      throw _link.broken('A file start out of turn.');
    }
    final held = message[2];
    if (held > 1 || message.length != (held == 1 ? 3 + fileSaltLength : 3)) {
      throw _link.broken('A file start of the wrong shape.');
    }
    // Its stale messages, if any, came before.
    _staleTag = null;
    fetch.started = true;
    fetch.stall?.cancel();
    if (held == 0) {
      unawaited(_finish(fetch, FileOutcome.notHeld));
      return;
    }
    unawaited(_open(fetch, Uint8List.fromList(message.sublist(3))));
  }

  Future<void> _open(_Fetch fetch, Uint8List salt) async {
    if (!await _hashHeld(fetch)) return;
    try {
      final opener = await FileOpener.start(
        fetch.key,
        fetch.name,
        fetch.want.size,
        salt,
      );
      final sink = await fetch.target.openAt(fetch.keep).timeout(appTime);
      if (fetch.finished) {
        unawaited(_closeQuietly(sink));
        return;
      }
      final left = fetch.want.size - fetch.keep;
      fetch
        ..opener = opener
        ..sink = sink
        ..kept = fetch.keep
        ..slowLeft = slowTime + slowTimePerPiece * ((left + 16383) >> 14);
    } on Object catch (error, stack) {
      if (fetch.finished) return;
      _link.onAppError(error, stack);
      return _finish(fetch, FileOutcome.appFailed, cancel: true);
    }
    _grant(fetch);
  }

  void _grant(_Fetch fetch) {
    if (fetch.finished) return;
    final count = pieceCount(fetch.want.size);
    var more = 0;
    while (fetch.granted + more - fetch.next < maxFileGrants &&
        fetch.granted + more < count) {
      more++;
    }
    if (more == 0) return;
    fetch.granted += more;
    _link.send(Uint8List.fromList([TransportType.fileGrant, fetch.tag, more]));
    _stallClock(fetch);
  }

  // Runs while a piece, or the start, is owed; a slow sink owes nothing.
  // The stall clock starts again with each piece; the slow clock only
  // pauses, while nothing is owed.
  void _stallClock(_Fetch fetch) {
    fetch.stall?.cancel();
    fetch.stall = null;
    final owed = !fetch.started || fetch.received < fetch.granted;
    final owing = fetch.owing;
    if (owing != null && (!owed || fetch.finished)) {
      owing.stop();
      fetch
        ..slowLeft = fetch.slowLeft! - owing.elapsed
        ..owing = null;
      fetch.slow?.cancel();
    }
    if (fetch.finished || !owed) return;
    fetch.stall = Timer(
      stallTime,
      () => unawaited(_finish(fetch, FileOutcome.stalled, cancel: true)),
    );
    final left = fetch.slowLeft;
    if (fetch.owing == null && left != null) {
      fetch
        ..owing = (Stopwatch()..start())
        ..slow = Timer(
          left,
          () => unawaited(_finish(fetch, FileOutcome.stalled, cancel: true)),
        );
    }
  }

  void _onPiece(Uint8List message) {
    if (message.length < 2 + fileTag) throw _link.broken('A short piece.');
    final tag = message[1];
    final fetch = _fetch;
    if (fetch == null || fetch.finished || tag != fetch.tag) {
      if (tag == _staleTag && _stalePieces > 0) {
        _stalePieces--;
        return;
      }
      throw _link.broken('A file piece out of turn.');
    }
    if (fetch.received == fetch.granted) {
      throw _link.broken('A file piece not granted.');
    }
    fetch.received++;
    fetch.waiting.add(Uint8List.sublistView(message, 2));
    _stallClock(fetch);
    unawaited(_write(fetch));
  }

  // Opens and writes the pieces arrived, one at a time, in order.
  Future<void> _write(_Fetch fetch) async {
    if (fetch.writing != null) return;
    final done = fetch.writing = Completer<void>();
    try {
      while (fetch.waiting.isNotEmpty && !fetch.finished) {
        final sealed = fetch.waiting.removeFirst();
        final Uint8List plain;
        try {
          plain = await fetch.opener!.open(fetch.next, sealed);
        } on FileSealError {
          unawaited(_finish(fetch, FileOutcome.badPiece, cancel: true));
          return;
        }
        if (fetch.finished) return;
        fetch.hash.add(plain);
        try {
          await fetch.sink!.add(plain).timeout(appTime);
        } on Object catch (error, stack) {
          if (fetch.finished) return;
          _link.onAppError(error, stack);
          unawaited(_finish(fetch, FileOutcome.appFailed, cancel: true));
          return;
        }
        fetch
          ..next += 1
          ..kept += plain.length;
        if (fetch.next == pieceCount(fetch.want.size)) {
          unawaited(_finishWhole(fetch));
          return;
        }
        _grant(fetch);
      }
    } finally {
      fetch.writing = null;
      done.complete();
    }
  }

  Future<void> _finishWhole(_Fetch fetch) async {
    fetch.hash.close();
    final same = _same(fetch.hash.hashBytes, fetch.want.sha256);
    fetch.kept = fetch.want.size;
    await _finish(fetch, same ? FileOutcome.arrived : FileOutcome.differs);
  }

  void _onFailed(Uint8List message) {
    if (message.length != 2) throw _link.broken('A file failure misshapen.');
    final tag = message[1];
    final fetch = _fetch;
    if (fetch == null || fetch.finished || tag != fetch.tag || !fetch.started) {
      if (tag == _staleTag && _staleFailed) {
        _staleFailed = false;
        _stalePieces = 0;
        return;
      }
      throw _link.broken('A file failure out of turn.');
    }
    unawaited(_finish(fetch, FileOutcome.senderFailed));
  }

  // Ends [fetch]: its sink closed, keeping what was written, and the other
  // side told to stop if [cancel].
  Future<void> _finish(
    _Fetch fetch,
    FileOutcome outcome, {
    bool cancel = false,
  }) async {
    if (fetch.finished) return;
    fetch.finished = true;
    fetch.stall?.cancel();
    fetch.slow?.cancel();
    if (cancel && !_ended) {
      _link.send(Uint8List.fromList([TransportType.fileCancel, fetch.tag]));
      _staleTag = fetch.tag;
      _staleStart = !fetch.started;
      _stalePieces = fetch.granted - fetch.received;
      _staleFailed = fetch.started;
    }
    // A piece being written finishes first, so what is kept is whole.
    if (fetch.writing case final writing?) {
      await writing.future.timeout(appTime, onTimeout: () {});
    }
    if (fetch.sink case final sink?) {
      try {
        await sink.close().timeout(appTime);
      } on Object catch (error, stack) {
        _link.onAppError(error, stack);
        if (outcome == FileOutcome.arrived || outcome == FileOutcome.differs) {
          outcome = FileOutcome.appFailed;
        }
      }
    }
    fetch.result.complete((outcome: outcome, kept: fetch.kept));
  }

  Future<void> _closeQuietly(FileSink sink) async {
    try {
      await sink.close().timeout(appTime);
    } on Object catch (error, stack) {
      _link.onAppError(error, stack);
    }
  }

  // --- Sending -----------------------------------------------------------

  _Serve? _serve;
  Uint8List? _waitingWant;

  // What the receiver may still send of a transfer this side ended: grants
  // and a cancel that crossed its end.
  int? _endedTag;
  var _endedGrants = 0;
  var _endedCancel = false;

  void _onWanted(Uint8List message) {
    if (message.length != _wantedLength) {
      throw _link.broken('An ask for a file of the wrong size.');
    }
    final data = ByteData.sublistView(message);
    final size = getUint64(data, 2 + KeyId.length + FileName.length);
    final from = data.getUint32(2 + KeyId.length + FileName.length + 8);
    // Both sides share the cap, so an honest receiver never asks past it.
    if (size < 0 || size > fileCap || from >= pieceCount(size)) {
      throw _link.broken('An ask for a file no engram here allows.');
    }
    final serve = _serve;
    if (serve != null) {
      // One may wait while a cancelled one unwinds; no more.
      if (!serve.cancelled || _waitingWant != null) {
        throw _link.broken('An ask for a file while one is being sent.');
      }
      _waitingWant = message;
      return;
    }
    _endedTag = null;
    unawaited(_startServing(message, size, from));
  }

  Future<void> _startServing(Uint8List message, int size, int from) async {
    final serve = _serve = _Serve(
      tag: message[1],
      key: KeyId(Uint8List.sublistView(message, 2, 2 + KeyId.length)),
      name: FileName(
        Uint8List.sublistView(
          message,
          2 + KeyId.length,
          2 + KeyId.length + FileName.length,
        ),
      ),
      size: size,
      from: from,
    );
    // Busy throughout, so a cancel meanwhile waits for it to unwind.
    serve.busy++;
    FileSealer? sealer;
    try {
      sealer = await _lookUp(serve);
    } finally {
      serve.busy--;
    }
    if (_ended) return;
    if (serve.cancelled) return _unwound(serve);
    if (sealer == null) {
      _link.send(Uint8List.fromList([TransportType.fileStart, serve.tag, 0]));
      return _endServing(serve);
    }
    serve.sealer = sealer;
    _link.send(
      Uint8List.fromList([
        TransportType.fileStart,
        serve.tag,
        1,
        ...sealer.salt,
      ]),
    );
  }

  // A sealer for the file asked for, or null if this device doesn't hold
  // it, under that key, at that size, or may not send it.
  Future<FileSealer?> _lookUp(_Serve serve) async {
    final store = _store;
    if (!_link.mayExchange() || store == null) return null;
    var late = false;
    final EngramKey? key;
    final int? held;
    try {
      // One deadline for both, so the receiver hears before it stalls; and
      // the second isn't asked once it has passed.
      (
        key,
        held,
      ) = await () async {
        final key = await _link.engramKey(serve.key);
        if (key == null || late) return (null, null);
        return (key, await store.fileSize(engram, serve.key, serve.name));
      }().timeout(
        readTime,
        onTimeout: () {
          late = true;
          throw TimeoutException('The app didn\'t answer in time.', readTime);
        },
      );
    } on Object catch (error, stack) {
      if (!_ended) _link.onAppError(error, stack);
      return null;
    }
    if (key == null || held != serve.size || !_link.mayExchange()) return null;
    return FileSealer.start(key, serve.name, serve.size, from: serve.from);
  }

  void _onGrant(Uint8List message) {
    if (message.length != 3) throw _link.broken('A file grant misshapen.');
    final tag = message[1];
    final count = message[2];
    final serve = _serve;
    if (serve == null || tag != serve.tag || serve.cancelled) {
      if (tag == _endedTag && _endedGrants < maxFileGrants) {
        _endedGrants++;
        return;
      }
      throw _link.broken('A file grant out of turn.');
    }
    final sealer = serve.sealer;
    if (sealer == null ||
        count < 1 ||
        serve.granted - serve.sent + count > maxFileGrants ||
        serve.granted + count > pieceCount(serve.size)) {
      throw _link.broken('A file grant past what may be granted.');
    }
    serve.granted += count;
    _link.poke();
  }

  void _onCancel(Uint8List message) {
    if (message.length != 2) throw _link.broken('A file cancel misshapen.');
    final tag = message[1];
    final serve = _serve;
    if (serve == null || tag != serve.tag || serve.cancelled) {
      if (tag == _endedTag && !_endedCancel) {
        _endedCancel = true;
        return;
      }
      throw _link.broken('A file cancel out of turn.');
    }
    serve.cancelled = true;
    _stopReading(serve);
    if (serve.busy == 0) _unwound(serve);
  }

  /// The next piece to send, or null if there is none now.
  Future<FilePiece?> nextPiece() async {
    while (true) {
      final serve = _serve;
      final sealer = serve?.sealer;
      if (serve == null ||
          sealer == null ||
          serve.cancelled ||
          serve.taken == serve.granted ||
          _ended) {
        return null;
      }
      if (!_link.mayExchange()) {
        _fail(serve);
        continue;
      }
      // Taken before anything waits.
      final number = serve.taken++;
      final Uint8List sealed;
      serve.busy++;
      try {
        final reader = serve.reader ??= ByteReader(
          _store!.openFile(
            engram,
            serve.key,
            serve.name,
            serve.from * filePiece,
          ),
        );
        final plain = await reader
            .read(pieceLength(serve.size, number))
            .timeout(readTime);
        if (plain == null) {
          throw StateError('The file ${serve.name} ended before its size.');
        }
        sealed = serve.cancelled || _ended
            ? Uint8List(0)
            : await sealer.sealNext(plain);
      } on Object catch (error, stack) {
        serve.busy--;
        if (serve.cancelled || _ended) {
          if (serve.busy == 0 && serve.cancelled) _unwound(serve);
          continue;
        }
        _link.onAppError(error, stack);
        _fail(serve);
        continue;
      }
      serve.busy--;
      if (serve.cancelled || _ended) {
        if (serve.busy == 0 && serve.cancelled) _unwound(serve);
        continue;
      }
      serve.sent++;
      final piece = (
        of: serve as Object,
        message: Uint8List(2 + sealed.length)
          ..[0] = TransportType.filePiece
          ..[1] = serve.tag
          ..setAll(2, sealed),
      );
      if (serve.taken == pieceCount(serve.size)) _endServing(serve);
      return piece;
    }
  }

  /// Whether [piece] may still be sent: its file wasn't cancelled.
  bool stillWanted(FilePiece piece) =>
      !_ended && !(piece.of as _Serve).cancelled;

  void _fail(_Serve serve) {
    _link.send(Uint8List.fromList([TransportType.fileFailed, serve.tag]));
    _endServing(serve);
  }

  void _endServing(_Serve serve) {
    _stopServing(serve);
    _endedTag = serve.tag;
    _endedGrants = 0;
    _endedCancel = false;
  }

  void _stopServing(_Serve serve) {
    _stopReading(serve);
    if (identical(_serve, serve)) _serve = null;
  }

  void _stopReading(_Serve serve) {
    final reader = serve.reader;
    serve.reader = null;
    if (reader != null) unawaited(reader.cancel());
  }

  // A cancelled file's last call to the app has returned: the next ask, if
  // one waits, is answered.
  void _unwound(_Serve serve) {
    _stopServing(serve);
    _endedTag = null;
    final waiting = _waitingWant;
    _waitingWant = null;
    if (waiting != null && !_ended) _onWanted(waiting);
  }
}

bool _same(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  var difference = 0;
  for (var i = 0; i < a.length; i++) {
    difference |= a[i] ^ b[i];
  }
  return difference == 0;
}

final class _Fetch {
  _Fetch({
    required this.tag,
    required this.want,
    required this.key,
    required this.name,
    required this.target,
  });

  final int tag;
  final FileWant want;
  final EngramKey key;
  final FileName name;
  final FileTarget target;
  final result = Completer<FileResult>();

  // The pure-Dart SHA-256 hashes as it goes; another may hold every byte.
  final hash = const DartSha256().newHashSink();

  var keep = 0;
  var kept = 0;
  var next = 0;
  var granted = 0;
  var received = 0;

  /// Whether the file was asked for: one held whole is only checked, and a
  /// start for it is out of turn.
  var asked = false;
  var started = false;
  var finished = false;
  FileOpener? opener;
  FileSink? sink;
  Timer? stall;
  Timer? slow;

  /// The slow clock: how long is left, and how long it has run since it
  /// last started, if it is running.
  Duration? slowLeft;
  Stopwatch? owing;
  Completer<void>? writing;
  final waiting = Queue<Uint8List>();
}

final class _Serve {
  _Serve({
    required this.tag,
    required this.key,
    required this.name,
    required this.size,
    required this.from,
  }) : taken = from,
       granted = from,
       sent = from;

  final int tag;
  final KeyId key;
  final FileName name;
  final int size;
  final int from;

  /// The next piece to read and seal.
  int taken;

  /// The pieces granted, and those sealed and handed to the writer, each
  /// counted from the file's first.
  int granted;
  int sent;
  FileSealer? sealer;
  ByteReader? reader;
  var cancelled = false;

  /// Calls to the app still out, which a cancel waits for.
  var busy = 0;
}
