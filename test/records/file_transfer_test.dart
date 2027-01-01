// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:async';
import 'dart:typed_data';

import 'package:brainframe_sync/src/connection/ensemble_id.dart';
import 'package:brainframe_sync/src/records/engram_limits.dart';
import 'package:brainframe_sync/src/records/file_seal.dart';
import 'package:brainframe_sync/src/records/file_transfer.dart';
import 'package:brainframe_sync/src/records/record_budget.dart';
import 'package:brainframe_sync/src/records/record_check.dart';
import 'package:brainframe_sync/src/records/record_format.dart';
import 'package:brainframe_sync/src/records/record_keys.dart';
import 'package:brainframe_sync/src/records/record_session.dart';
import 'package:brainframe_sync/src/records/record_transport.dart';
import 'package:cryptography/cryptography.dart';
import 'package:test/test.dart';

import 'channels.dart';
import 'fixtures.dart';

const short = Timeout(Duration(seconds: 20));

final sizes = EngramLimits(noteLimit: 4096, fileCap: 1 << 22);
final key = EngramKey(
  KeyId(List.filled(KeyId.length, 5)),
  List.generate(32, (i) => i * 3),
);

const quick = RecordLimits(
  stallTime: Duration(milliseconds: 400),
  fileReadTime: Duration(milliseconds: 200),
  appTime: Duration(milliseconds: 400),
);

/// [size] bytes, each from [seed] and its offset.
Uint8List bytesOf(int size, [int seed = 0]) =>
    Uint8List.fromList([for (var i = 0; i < size; i++) (i * 7 + seed) & 0xff]);

Future<List<int>> shaOf(List<int> bytes) async =>
    (await Sha256().hash(bytes)).bytes;

/// A sender's files, by name.
final class Files implements FileStore {
  final byName = <FileName, Uint8List>{};
  var sizeCalls = 0;
  var opened = <int>[];
  Completer<void>? holdSize;
  Object? failSize;
  Duration? sizeDelay;

  /// While set, the stream waits for it before its first part.
  Completer<void>? holdRead;

  /// Ends the stream after this many bytes, or stops answering there.
  int? cutAt;
  var hangAtCut = false;

  /// The bytes in each part the stream gives.
  var chunk = 10000;

  Future<FileName> add(Uint8List bytes) async {
    final name = await fileName(key, await shaOf(bytes));
    byName[name] = bytes;
    return name;
  }

  @override
  Future<int?> fileSize(EnsembleId engram, KeyId key, FileName name) async {
    sizeCalls++;
    await holdSize?.future;
    if (sizeDelay case final delay?) await Future<void>.delayed(delay);
    if (failSize case final error?) throw error;
    return byName[name]?.length;
  }

  @override
  Stream<List<int>> openFile(
    EnsembleId engram,
    KeyId key,
    FileName name,
    int offset,
  ) async* {
    opened.add(offset);
    await holdRead?.future;
    final bytes = byName[name]!;
    for (var at = offset; at < bytes.length; at += chunk) {
      if (cutAt case final cut? when at >= cut) {
        if (hangAtCut) await Completer<void>().future;
        return;
      }
      final end = at + chunk < bytes.length ? at + chunk : bytes.length;
      yield Uint8List.sublistView(bytes, at, end);
    }
  }
}

/// Where a file arriving goes: held in memory.
final class Target implements FileTarget, FileSink {
  Target([Uint8List? held]) : bytes = BytesBuilder()..add(held ?? []);

  BytesBuilder bytes;
  int? heldOverride;
  Object? failHeld;
  Object? failClose;
  int? keptAt;
  var closed = 0;
  var readHeldAsked = <int>[];

  /// While set, each write waits for it.
  Completer<void>? holdWrites;
  Object? failWrite;
  Object? failOpen;
  var writes = 0;

  @override
  int get held {
    if (failHeld case final error?) throw error;
    return heldOverride ?? bytes.length;
  }

  @override
  Stream<List<int>> readHeld(int length) {
    // Counted when asked, not when read.
    readHeldAsked.add(length);
    return _readHeld(length);
  }

  Stream<List<int>> _readHeld(int length) async* {
    final all = bytes.toBytes();
    for (var at = 0; at < length && at < all.length; at += 30000) {
      final end = at + 30000 < length ? at + 30000 : length;
      yield Uint8List.sublistView(all, at, end < all.length ? end : all.length);
    }
  }

  @override
  Future<FileSink> openAt(int keep) async {
    if (failOpen case final error?) throw error;
    keptAt = keep;
    final all = bytes.toBytes();
    bytes = BytesBuilder()..add(Uint8List.sublistView(all, 0, keep));
    return this;
  }

  @override
  Future<void> add(Uint8List data) async {
    writes++;
    await holdWrites?.future;
    if (failWrite case final error?) throw error;
    bytes.add(data);
  }

  @override
  Future<void> close() async {
    closed++;
    if (failClose case final error?) throw error;
  }

  Uint8List get written => bytes.toBytes();
}

/// One device: a session, its files, and what it heard.
final class Node {
  Node(
    this.channel, {
    Files? files,
    bool serve = true,
    RecordBudget? budget,
    Object? peer,
    RecordLimits limits = quick,
    bool Function()? mayExchange,
    EngramLimits? engramLimits,
    RecordStore? records,
  }) : files = files ?? Files() {
    policy.keys[key.id] = key;
    session = RecordSession(
      channel: channel,
      engram: engram,
      peer: peer ?? Object(),
      engramLimits: engramLimits ?? sizes,
      checker: RecordChecker(
        policy: policy,
        onAppError: (error, _) => errors.add(error),
      ),
      store: records ?? _NoRecords(),
      budget: budget ?? RecordBudget(),
      onAppError: (error, _) => errors.add(error),
      limits: limits,
      mayExchange: mayExchange,
      files: serve ? this.files : null,
    );
  }

  final MemoryChannel channel;
  final Files files;
  final policy = FakePolicy();
  final errors = <Object>[];
  late final RecordSession session;

  Iterable<Uint8List> sentOf(int type) =>
      channel.sent.where((m) => m[0] == type);
}

final class _NoRecords implements RecordStore {
  @override
  Stream<List<int>> openRecord(engram, document, edit) =>
      throw StateError('no records');

  @override
  Future<void> save(engram, check, record) async {}
}

(Node, Node) pair({
  Files? files,
  bool serve = true,
  RecordLimits limits = quick,
  bool Function()? senderMayExchange,
}) {
  final (a, b) = MemoryChannel.pair();
  return (
    Node(a, limits: limits),
    Node(
      b,
      files: files,
      serve: serve,
      limits: limits,
      mayExchange: senderMayExchange,
    ),
  );
}

FileWant wantOf(List<int> sha, int size, [KeyId? id]) =>
    (key: id ?? key.id, sha256: sha, size: size);

/// A session that speaks to a test by hand.
final class Raw {
  Raw({
    Files? files,
    RecordLimits limits = quick,
    bool serve = true,
    this.engramLimits,
    RecordStore? records,
  }) {
    final (a, b) = MemoryChannel.pair();
    node = Node(
      a,
      files: files,
      limits: limits,
      serve: serve,
      engramLimits: engramLimits,
      records: records,
    );
    raw = b;
  }

  final EngramLimits? engramLimits;

  late final Node node;
  late final MemoryChannel raw;

  Future<void> open() async {
    final hello = ByteData(14)
      ..setUint8(0, TransportType.hello)
      ..setUint8(1, recordFormatVersion)
      ..setUint32(2, (engramLimits ?? sizes).noteLimit);
    setUint64(hello, 6, (engramLimits ?? sizes).fileCap);
    await raw.send(hello.buffer.asUint8List());
    expect((await raw.receive())![0], TransportType.hello);
  }

  /// The next message of [type], skipping others.
  Future<Uint8List> nextOf(int type) async {
    while (true) {
      final message = await raw.receive();
      if (message == null) throw StateError('closed');
      if (message[0] == type) return message;
    }
  }

  Future<void> send(List<int> message) => raw.send(message);

  Future<SessionEnd> get ended => node.session.done;
}

Uint8List wanted(int tag, FileName name, int size, {int from = 0, KeyId? id}) {
  final data = ByteData(62)
    ..setUint8(0, TransportType.fileWanted)
    ..setUint8(1, tag);
  final bytes = data.buffer.asUint8List()
    ..setAll(2, (id ?? key.id).bytes)
    ..setAll(18, name.bytes);
  setUint64(data, 50, size);
  data.setUint32(58, from);
  return bytes;
}

void main() {
  group('a file arriving', () {
    test('arrives whole, checked, through the app\'s sink', () async {
      final (a, b) = pair();
      final file = bytesOf(2 * filePiece + 7);
      await b.files.add(file);
      final target = Target();
      final result = await a.session.fetchFile(
        wantOf(await shaOf(file), file.length),
        target,
      );
      expect(result, (outcome: FileOutcome.arrived, kept: file.length));
      expect(target.written, file);
      expect(target.closed, 1);
      expect(target.keptAt, 0);
      expect(target.readHeldAsked, isEmpty);
      expect(b.sentOf(TransportType.filePiece), hasLength(3));
      expect(a.errors, isEmpty);
    }, timeout: short);

    test('an empty file arrives', () async {
      final (a, b) = pair();
      await b.files.add(Uint8List(0));
      final target = Target();
      final result = await a.session.fetchFile(
        wantOf(await shaOf(const []), 0),
        target,
      );
      expect(result, (outcome: FileOutcome.arrived, kept: 0));
      expect(b.sentOf(TransportType.filePiece).single.length, 2 + fileTag);
    }, timeout: short);

    test('one that differs from its SHA-256 is told, and kept', () async {
      final (a, b) = pair();
      final file = bytesOf(100);
      final name = await fileName(key, await shaOf(file));
      b.files.byName[name] = bytesOf(100, 1);
      final target = Target();
      final result = await a.session.fetchFile(
        wantOf(await shaOf(file), 100),
        target,
      );
      expect(result, (outcome: FileOutcome.differs, kept: 100));
      expect(target.written, bytesOf(100, 1));
    }, timeout: short);

    test('not held, at another size, or under another key', () async {
      final (a, b) = pair();
      final file = bytesOf(100);
      await b.files.add(file);
      final sha = await shaOf(file);
      expect(await a.session.fetchFile(wantOf(sha, 99), Target()), (
        outcome: FileOutcome.notHeld,
        kept: 0,
      ));
      expect(await a.session.fetchFile(wantOf(await shaOf([1]), 1), Target()), (
        outcome: FileOutcome.notHeld,
        kept: 0,
      ));
      final other = EngramKey(KeyId(List.filled(16, 9)), List.filled(32, 1));
      a.policy.keys[other.id] = other;
      expect(await a.session.fetchFile(wantOf(sha, 100, other.id), Target()), (
        outcome: FileOutcome.notHeld,
        kept: 0,
      ));
      expect(a.session.isEnded, isFalse);
    }, timeout: short);

    test('a device serving no files holds none', () async {
      final (a, b) = pair(serve: false);
      await b.files.add(bytesOf(10));
      expect(
        await a.session.fetchFile(
          wantOf(await shaOf(bytesOf(10)), 10),
          Target(),
        ),
        (outcome: FileOutcome.notHeld, kept: 0),
      );
      expect(b.files.sizeCalls, 0);
    }, timeout: short);

    test('a file larger than the cap, or a key not held, is the app\'s '
        'mistake', () async {
      final (a, _) = pair();
      expect(
        () => a.session.fetchFile(wantOf(List.filled(32, 0), -1), Target()),
        throwsArgumentError,
      );
      expect(
        () => a.session.fetchFile(
          wantOf(List.filled(32, 0), sizes.fileCap + 1),
          Target(),
        ),
        throwsArgumentError,
      );
      expect(
        () => a.session.fetchFile(wantOf(List.filled(31, 0), 1), Target()),
        throwsArgumentError,
      );
      expect(
        () => a.session.fetchFile(
          wantOf(List.filled(32, 0), 1, KeyId(List.filled(16, 8))),
          Target(),
        ),
        throwsStateError,
      );
    }, timeout: short);

    test('one at a time on a session', () async {
      final files = Files()..holdSize = Completer();
      final (a, b) = pair(files: files);
      final file = bytesOf(10);
      await files.add(file);
      final want = wantOf(await shaOf(file), 10);
      final first = a.session.fetchFile(want, Target());
      await pumpEventQueue();
      expect(() => a.session.fetchFile(want, Target()), throwsStateError);
      files.holdSize!.complete();
      expect((await first).outcome, FileOutcome.arrived);
      expect(
        (await a.session.fetchFile(want, Target())).outcome,
        FileOutcome.arrived,
      );
    }, timeout: short);
  });

  group('picking up where it stopped', () {
    test('from what is held, on a piece boundary', () async {
      final (a, b) = pair();
      final file = bytesOf(3 * filePiece + 9);
      await b.files.add(file);
      final target = Target(Uint8List.sublistView(file, 0, filePiece));
      final result = await a.session.fetchFile(
        wantOf(await shaOf(file), file.length),
        target,
      );
      expect(result, (outcome: FileOutcome.arrived, kept: file.length));
      expect(target.written, file);
      expect(target.readHeldAsked, [filePiece]);
      expect(b.files.opened, [filePiece]);
      expect(b.sentOf(TransportType.filePiece), hasLength(3));
    }, timeout: short);

    test('off a boundary, from the last boundary before', () async {
      final (a, b) = pair();
      final file = bytesOf(3 * filePiece + 9);
      await b.files.add(file);
      final target = Target(Uint8List.sublistView(file, 0, 2 * filePiece - 5));
      final result = await a.session.fetchFile(
        wantOf(await shaOf(file), file.length),
        target,
      );
      expect(result.outcome, FileOutcome.arrived);
      expect(target.keptAt, filePiece);
      expect(target.written, file);
      expect(b.sentOf(TransportType.filePiece), hasLength(3));
    }, timeout: short);

    test('held whole: only checked, nothing asked', () async {
      final (a, b) = pair();
      final file = bytesOf(filePiece + 3);
      await b.files.add(file);
      final sha = await shaOf(file);
      expect(
        await a.session.fetchFile(wantOf(sha, file.length), Target(file)),
        (outcome: FileOutcome.arrived, kept: file.length),
      );
      expect(
        await a.session.fetchFile(
          wantOf(sha, file.length),
          Target(bytesOf(file.length, 3)),
        ),
        (outcome: FileOutcome.differs, kept: file.length),
      );
      expect(a.sentOf(TransportType.fileWanted), isEmpty);
    }, timeout: short);

    test('more held than the file: started again', () async {
      final (a, b) = pair();
      final file = bytesOf(100);
      await b.files.add(file);
      final target = Target(bytesOf(150));
      final result = await a.session.fetchFile(
        wantOf(await shaOf(file), 100),
        target,
      );
      expect(result.outcome, FileOutcome.arrived);
      expect(target.keptAt, 0);
      expect(target.written, file);
    }, timeout: short);

    test('more held than a file of pieces: started again', () async {
      final (a, b) = pair();
      final file = bytesOf(filePiece + 10);
      await b.files.add(file);
      final target = Target(bytesOf(3 * filePiece + 1));
      final result = await a.session.fetchFile(
        wantOf(await shaOf(file), file.length),
        target,
      );
      expect(result.outcome, FileOutcome.arrived);
      expect(target.keptAt, 0);
    }, timeout: short);

    test('a part held that was changed is caught at the end', () async {
      final (a, b) = pair();
      final file = bytesOf(filePiece + 10);
      await b.files.add(file);
      final target = Target(bytesOf(filePiece, 9));
      final result = await a.session.fetchFile(
        wantOf(await shaOf(file), file.length),
        target,
      );
      expect(result.outcome, FileOutcome.differs);
    }, timeout: short);

    test(
      'the part held is hashed only once the sender holds the file',
      () async {
        final (a, _) = pair();
        final target = Target(bytesOf(filePiece));
        final result = await a.session.fetchFile(
          wantOf(List.filled(32, 1), 2 * filePiece),
          target,
        );
        expect(result, (outcome: FileOutcome.notHeld, kept: filePiece));
        expect(target.readHeldAsked, isEmpty);
      },
      timeout: short,
    );

    test('a part held that is shorter than said fails the app', () async {
      final (a, b) = pair();
      final file = bytesOf(2 * filePiece);
      await b.files.add(file);
      final target = Target(Uint8List.sublistView(file, 0, 10))
        ..heldOverride = filePiece;
      final result = await a.session.fetchFile(
        wantOf(await shaOf(file), file.length),
        target,
      );
      expect(result.outcome, FileOutcome.appFailed);
      expect(a.errors, hasLength(1));
      expect(a.sentOf(TransportType.fileCancel), hasLength(1));
    }, timeout: short);
  });

  group('the app failing', () {
    test('to say what it holds', () async {
      final (a, _) = pair();
      final target = Target()..failHeld = StateError('disk');
      expect(await a.session.fetchFile(wantOf(List.filled(32, 0), 5), target), (
        outcome: FileOutcome.appFailed,
        kept: 0,
      ));
      expect(a.errors, hasLength(1));
      expect(a.sentOf(TransportType.fileWanted), isEmpty);
    }, timeout: short);

    test('to close a file that arrived', () async {
      final (a, b) = pair();
      final file = bytesOf(10);
      await b.files.add(file);
      final target = Target()..failClose = StateError('disk');
      expect(
        (await a.session.fetchFile(
          wantOf(await shaOf(file), 10),
          target,
        )).outcome,
        FileOutcome.appFailed,
      );
      expect(a.errors, hasLength(1));
    }, timeout: short);

    test('to say what it holds, as a sender', () async {
      final files = Files()..failSize = StateError('disk');
      final (a, b) = pair(files: files);
      expect(
        (await a.session.fetchFile(
          wantOf(List.filled(32, 0), 5),
          Target(),
        )).outcome,
        FileOutcome.notHeld,
      );
      expect(b.errors, hasLength(1));
    }, timeout: short);
  });

  test('the sender answers within its time, both questions together', () async {
    // Each question inside the sender's 300 ms, both past the stall's 400.
    final limits = const RecordLimits(
      stallTime: Duration(milliseconds: 400),
      fileReadTime: Duration(milliseconds: 300),
    );
    final files = Files()..sizeDelay = const Duration(milliseconds: 250);
    final (a, b) = pair(files: files, limits: limits);
    b.policy.keyDelay = const Duration(milliseconds: 250);
    final file = bytesOf(10);
    await files.add(file);
    expect(
      (await a.session.fetchFile(
        wantOf(await shaOf(file), 10),
        Target(),
      )).outcome,
      FileOutcome.notHeld,
    );
    expect(a.sentOf(TransportType.fileCancel), isEmpty);
  }, timeout: short);

  test('the sender asks nothing more once its time has passed', () async {
    final limits = const RecordLimits(
      stallTime: Duration(milliseconds: 600),
      fileReadTime: Duration(milliseconds: 200),
    );
    final (a, b) = pair(limits: limits);
    b.policy.keyDelay = const Duration(milliseconds: 300);
    final file = bytesOf(10);
    await b.files.add(file);
    expect(
      (await a.session.fetchFile(
        wantOf(await shaOf(file), 10),
        Target(),
      )).outcome,
      FileOutcome.notHeld,
    );
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(b.files.sizeCalls, 0);
    expect(b.errors.single, isA<TimeoutException>());
  }, timeout: short);

  group('the pace', () {
    test('at most four pieces granted ahead of the sink', () async {
      final (a, b) = pair();
      final file = bytesOf(10 * filePiece);
      await b.files.add(file);
      final target = Target()..holdWrites = Completer();
      final result = a.session.fetchFile(
        wantOf(await shaOf(file), file.length),
        target,
      );
      for (var i = 0; i < 20; i++) {
        await pumpEventQueue();
      }
      expect(b.sentOf(TransportType.filePiece), hasLength(maxFileGrants));
      expect(target.writes, 1);
      target.holdWrites!.complete();
      target.holdWrites = null;
      expect((await result).outcome, FileOutcome.arrived);
      expect(target.written, file);
    }, timeout: short);

    test('a slow sink is not a stall', () async {
      final (a, b) = pair(
        limits: const RecordLimits(
          stallTime: Duration(milliseconds: 300),
          fileReadTime: Duration(milliseconds: 200),
          appTime: Duration(seconds: 5),
        ),
      );
      final file = bytesOf(2 * filePiece);
      await b.files.add(file);
      final target = Target()..holdWrites = Completer();
      final result = a.session.fetchFile(
        wantOf(await shaOf(file), file.length),
        target,
      );
      // Past the stall time, though not the app's.
      await Future<void>.delayed(const Duration(milliseconds: 700));
      target.holdWrites!.complete();
      expect((await result).outcome, FileOutcome.arrived);
    }, timeout: short);

    test('a sink that doesn\'t write in time fails the app, keeping what was '
        'written', () async {
      final (a, b) = pair();
      final file = bytesOf(3 * filePiece);
      await b.files.add(file);
      final target = Target();
      var n = 0;
      final hold = Completer<void>();
      final result = a.session.fetchFile(
        wantOf(await shaOf(file), file.length),
        _Hanging(target, () => ++n == 2 ? hold.future : null),
      );
      expect(await result, (outcome: FileOutcome.appFailed, kept: filePiece));
      expect(a.sentOf(TransportType.fileCancel), hasLength(1));
      expect(a.session.isEnded, isFalse);
      hold.complete();
    }, timeout: short);

    test('a sink that fails fails the app', () async {
      final (a, b) = pair();
      final file = bytesOf(100);
      await b.files.add(file);
      final target = Target()..failWrite = StateError('disk');
      expect(
        (await a.session.fetchFile(
          wantOf(await shaOf(file), 100),
          target,
        )).outcome,
        FileOutcome.appFailed,
      );
      final opening = Target()..failOpen = StateError('disk');
      expect(
        (await a.session.fetchFile(
          wantOf(await shaOf(file), 100),
          opening,
        )).outcome,
        FileOutcome.appFailed,
      );
      expect(a.errors, hasLength(2));
    }, timeout: short);
  });

  group('when it stops', () {
    test('a sender whose file ends short says so', () async {
      final files = Files()..cutAt = filePiece + 20000;
      final (a, b) = pair(files: files);
      final file = bytesOf(3 * filePiece);
      await files.add(file);
      final target = Target();
      final result = await a.session.fetchFile(
        wantOf(await shaOf(file), file.length),
        target,
      );
      expect(result, (outcome: FileOutcome.senderFailed, kept: filePiece));
      expect(b.errors, hasLength(1));
      expect(target.written, Uint8List.sublistView(file, 0, filePiece));
      expect(target.closed, 1);
    }, timeout: short);

    test('a sender that stops answering is told why, before a stall', () async {
      final files = Files()
        ..cutAt = filePiece
        ..hangAtCut = true;
      final (a, b) = pair(files: files);
      final file = bytesOf(2 * filePiece);
      await files.add(file);
      final result = await a.session.fetchFile(
        wantOf(await shaOf(file), file.length),
        Target(),
      );
      expect(result, (outcome: FileOutcome.senderFailed, kept: filePiece));
      expect(b.errors.single, isA<TimeoutException>());
    }, timeout: short);

    test('a sender that says nothing stalls, and is cancelled', () async {
      final by = Raw();
      await by.open();
      final file = bytesOf(100);
      final result = by.node.session.fetchFile(
        wantOf(await shaOf(file), 100),
        Target(),
      );
      await by.nextOf(TransportType.fileWanted);
      expect(await result, (outcome: FileOutcome.stalled, kept: 0));
      expect((await by.nextOf(TransportType.fileCancel))[1], 0);
      expect(by.node.session.isEnded, isFalse);
    }, timeout: short);

    test('a piece that doesn\'t open stops that file alone', () async {
      final by = Raw();
      await by.open();
      final file = bytesOf(2 * filePiece);
      final target = Target();
      final result = by.node.session.fetchFile(
        wantOf(await shaOf(file), file.length),
        target,
      );
      final ask = await by.nextOf(TransportType.fileWanted);
      final name = FileName(ask.sublist(18, 50));
      final sealer = await FileSealer.start(key, name, file.length);
      await by.send([TransportType.fileStart, 0, 1, ...sealer.salt]);
      expect((await by.nextOf(TransportType.fileGrant))[2], 2);
      final good = await sealer.sealNext(file.sublist(0, filePiece));
      await by.send([TransportType.filePiece, 0, ...good]);
      final bad = await sealer.sealNext(file.sublist(filePiece));
      bad[5] ^= 1;
      await by.send([TransportType.filePiece, 0, ...bad]);
      expect(await result, (outcome: FileOutcome.badPiece, kept: filePiece));
      await by.nextOf(TransportType.fileCancel);
      expect(by.node.session.isEnded, isFalse);
    }, timeout: short);

    test('a sender sending too slowly is stopped, keeping what came', () async {
      // 131,000 bytes to come: 8 lots of 16 KiB, 200 ms + 8 × 50 ms.
      final by = Raw(
        limits: const RecordLimits(
          stallTime: Duration(milliseconds: 500),
          slowTime: Duration(milliseconds: 200),
          slowTimePerPiece: Duration(milliseconds: 50),
          appTime: Duration(seconds: 5),
        ),
      );
      await by.open();
      final file = bytesOf(2 * filePiece);
      final result = by.node.session.fetchFile(
        wantOf(await shaOf(file), file.length),
        Target(),
      );
      final ask = await by.nextOf(TransportType.fileWanted);
      final sealer = await FileSealer.start(
        key,
        FileName(ask.sublist(18, 50)),
        file.length,
      );
      await by.send([TransportType.fileStart, 0, 1, ...sealer.salt]);
      await by.nextOf(TransportType.fileGrant);
      // Each inside the stall time; both together past the slow time.
      for (var n = 0; n < 2; n++) {
        await Future<void>.delayed(const Duration(milliseconds: 350));
        if (n == 1) break;
        final piece = await sealer.sealNext(file.sublist(0, filePiece));
        await by.send([TransportType.filePiece, 0, ...piece]);
      }
      expect(await result, (outcome: FileOutcome.stalled, kept: filePiece));
      await by.nextOf(TransportType.fileCancel);
    }, timeout: short);

    test('the slow clock keeps what it ran before a pause', () async {
      // 327,500 bytes to come: 20 lots of 16 KiB, 200 ms + 20 × 25 ms.
      final by = Raw(
        limits: const RecordLimits(
          stallTime: Duration(milliseconds: 500),
          slowTime: Duration(milliseconds: 200),
          slowTimePerPiece: Duration(milliseconds: 25),
          appTime: Duration(seconds: 5),
        ),
      );
      await by.open();
      final file = bytesOf(5 * filePiece);
      final hold = Completer<void>();
      var n = 0;
      final result = by.node.session.fetchFile(
        wantOf(await shaOf(file), file.length),
        _Hanging(Target(), () => ++n == 1 ? hold.future : null),
      );
      final ask = await by.nextOf(TransportType.fileWanted);
      final sealer = await FileSealer.start(
        key,
        FileName(ask.sublist(18, 50)),
        file.length,
      );
      await by.send([TransportType.fileStart, 0, 1, ...sealer.salt]);
      expect((await by.nextOf(TransportType.fileGrant))[2], 4);
      // Four pieces, 400 ms owed; then a pause, the sink held.
      for (var i = 0; i < 4; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        final piece = await sealer.sealNext(
          file.sublist(i * filePiece, (i + 1) * filePiece),
        );
        await by.send([TransportType.filePiece, 0, ...piece]);
      }
      await Future<void>.delayed(const Duration(milliseconds: 800));
      hold.complete();
      await by.nextOf(TransportType.fileGrant);
      // The last inside the stall time, but 850 ms owed in all: past 700.
      await Future<void>.delayed(const Duration(milliseconds: 450));
      final last = await sealer.sealNext(file.sublist(4 * filePiece));
      await by.send([TransportType.filePiece, 0, ...last]);
      expect(await result, (outcome: FileOutcome.stalled, kept: 4 * filePiece));
    }, timeout: short);

    test('a slow sink doesn\'t count against the sender', () async {
      final (a, b) = pair(
        limits: const RecordLimits(
          stallTime: Duration(milliseconds: 500),
          slowTime: Duration(milliseconds: 200),
          slowTimePerPiece: Duration(milliseconds: 20),
          fileReadTime: Duration(milliseconds: 300),
          appTime: Duration(seconds: 5),
        ),
      );
      final file = bytesOf(3 * filePiece);
      await b.files.add(file);
      var n = 0;
      final result = a.session.fetchFile(
        wantOf(await shaOf(file), file.length),
        _Hanging(
          Target(),
          () => ++n == 1
              ? Future<void>.delayed(const Duration(milliseconds: 800))
              : null,
        ),
      );
      expect((await result).outcome, FileOutcome.arrived);
    }, timeout: short);

    test('the session ending keeps what was written', () async {
      final (a, b) = pair();
      final file = bytesOf(4 * filePiece);
      await b.files.add(file);
      final target = Target();
      var n = 0;
      final hold = Completer<void>();
      final result = a.session.fetchFile(
        wantOf(await shaOf(file), file.length),
        _Hanging(target, () => ++n == 3 ? hold.future : null),
      );
      while (n < 3) {
        await pumpEventQueue();
      }
      a.session.close();
      await pumpEventQueue();
      hold.complete();
      expect(await result, (outcome: FileOutcome.ended, kept: 3 * filePiece));
      expect(target.closed, 1);
    }, timeout: short);

    test('asking on an ended session', () async {
      final (a, _) = pair();
      a.session.close();
      expect(
        await a.session.fetchFile(wantOf(List.filled(32, 0), 1), Target()),
        (outcome: FileOutcome.ended, kept: 0),
      );
    }, timeout: short);
  });

  group('room for files', () {
    test('one from each peer, and none from two', () async {
      final budget = RecordBudget(files: 4);
      final peer = Object();
      final (c1a, c1b) = MemoryChannel.pair();
      final (c2a, c2b) = MemoryChannel.pair();
      final files = Files()..holdSize = Completer();
      final file = bytesOf(10);
      await files.add(file);
      final a1 = Node(c1a, budget: budget, peer: peer);
      final a2 = Node(c2a, budget: budget, peer: Object());
      Node(c1b, files: files);
      Node(c2b, files: files);
      final want = wantOf(await shaOf(file), 10);
      final first = a1.session.fetchFile(want, Target());
      await pumpEventQueue();
      expect(budget.filesArriving, 1);
      // The same file from another peer: on its way already.
      expect(await a2.session.fetchFile(want, Target()), (
        outcome: FileOutcome.busy,
        kept: 0,
      ));
      files.holdSize!.complete();
      expect((await first).outcome, FileOutcome.arrived);
      expect(budget.filesArriving, 0);
    }, timeout: short);

    test('at most four across every connection', () {
      final budget = RecordBudget();
      for (var i = 0; i < 4; i++) {
        expect(budget.claimFile(i, 'file $i'), isTrue);
      }
      expect(budget.claimFile(4, 'file 4'), isFalse);
      budget.releaseFile(3, 'file 3');
      // Room, but this peer is sending one already.
      expect(budget.claimFile(0, 'file 5'), isFalse);
      expect(budget.claimFile(5, 'file 0'), isFalse);
      expect(budget.claimFile(3, 'file 3'), isTrue);
      budget.releaseFile(0, 'not it');
      expect(budget.filesArriving, 4);
      budget.releaseFile(0, 'file 0');
      expect(budget.claimFile(4, 'file 4'), isTrue);
    });
  });

  group('members only', () {
    test('a peer no longer a member isn\'t asked', () async {
      final (a1, b1) = MemoryChannel.pair();
      final a = Node(a1, mayExchange: () => false);
      Node(b1);
      expect(
        () => a.session.fetchFile(wantOf(List.filled(32, 0), 1), Target()),
        throwsStateError,
      );
    }, timeout: short);

    test('nor sent a file', () async {
      var member = true;
      final (a, b) = pair(senderMayExchange: () => member);
      final file = bytesOf(10);
      await b.files.add(file);
      member = false;
      expect(
        (await a.session.fetchFile(
          wantOf(await shaOf(file), 10),
          Target(),
        )).outcome,
        FileOutcome.notHeld,
      );
      expect(b.files.sizeCalls, 0);
    }, timeout: short);

    test('and one that stops being a member stops the file', () async {
      var member = true;
      final (a, b) = pair(senderMayExchange: () => member);
      final file = bytesOf(3 * filePiece);
      await b.files.add(file);
      final target = Target();
      var n = 0;
      final result = a.session.fetchFile(
        wantOf(await shaOf(file), file.length),
        _Hanging(target, () {
          if (++n == 1) member = false;
          return null;
        }),
      );
      final got = await result;
      expect(got.outcome, FileOutcome.senderFailed);
      expect(got.kept, lessThan(file.length));
    }, timeout: short);
  });

  group('sending, the protocol', () {
    late Raw by;
    late FileName name;
    final file = bytesOf(3 * filePiece);

    setUp(() async {
      by = Raw(files: Files());
      name = await by.node.files.add(file);
      await by.open();
    });

    Future<Uint8List> started() async {
      await by.send(wanted(0, name, file.length));
      final start = await by.nextOf(TransportType.fileStart);
      expect(start[2], 1);
      return start;
    }

    test('sends what is granted, in order, and no more', () async {
      final start = await started();
      final opener = await FileOpener.start(
        key,
        name,
        file.length,
        start.sublist(3),
      );
      await by.send([TransportType.fileGrant, 0, 2]);
      for (var n = 0; n < 2; n++) {
        final piece = await by.nextOf(TransportType.filePiece);
        expect(piece[1], 0);
        expect(
          await opener.open(n, piece.sublist(2)),
          file.sublist(n * filePiece, (n + 1) * filePiece),
        );
      }
      await pumpEventQueue();
      expect(by.node.sentOf(TransportType.filePiece), hasLength(2));
    }, timeout: short);

    test('from the piece asked', () async {
      await by.send(wanted(0, name, file.length, from: 2));
      final start = await by.nextOf(TransportType.fileStart);
      await by.send([TransportType.fileGrant, 0, 1]);
      final piece = await by.nextOf(TransportType.filePiece);
      final opener = await FileOpener.start(
        key,
        name,
        file.length,
        start.sublist(3),
      );
      expect(
        await opener.open(2, piece.sublist(2)),
        file.sublist(2 * filePiece),
      );
      expect(by.node.files.opened, [2 * filePiece]);
    }, timeout: short);

    test('a cancel, then another ask, waits for the app', () async {
      by.node.files.holdSize = Completer();
      await by.send(wanted(0, name, file.length));
      await by.send([TransportType.fileCancel, 0]);
      await by.send(wanted(1, name, file.length));
      await pumpEventQueue();
      expect(by.node.files.sizeCalls, 1);
      by.node.files.holdSize!.complete();
      final start = await by.nextOf(TransportType.fileStart);
      expect(start[1], 1);
      expect(by.node.sentOf(TransportType.fileStart), hasLength(1));
      expect(by.node.files.sizeCalls, 2);
    }, timeout: short);

    test(
      'a cancel while reading unwinds, and the next ask is answered',
      () async {
        // Reads given long enough that only stopping them unwinds in time.
        by = Raw(
          files: Files(),
          limits: const RecordLimits(
            stallTime: Duration(seconds: 20),
            fileReadTime: Duration(seconds: 10),
          ),
        );
        name = await by.node.files.add(file);
        await by.open();
        by.node.files
          ..cutAt = 0
          ..hangAtCut = true;
        await started();
        await by.send([TransportType.fileGrant, 0, 1]);
        await pumpEventQueue();
        await by.send([TransportType.fileCancel, 0]);
        by.node.files.hangAtCut = false;
        by.node.files.cutAt = null;
        await by.send(wanted(1, name, file.length));
        final start = await by
            .nextOf(TransportType.fileStart)
            .timeout(const Duration(seconds: 3));
        expect(start[1], 1);
        await by.send([TransportType.fileGrant, 1, 1]);
        expect((await by.nextOf(TransportType.filePiece))[1], 1);
        expect(by.node.errors, isEmpty);
      },
      timeout: short,
    );

    test(
      'a piece sealed for a file cancelled before it went is dropped',
      () async {
        final start = await started();
        expect(start[2], 1);
        by.node.files.holdRead = Completer();
        await by.send([TransportType.fileGrant, 0, 1]);
        await pumpEventQueue();
        // The writer busy sending another message while the piece is sealed.
        final gate = by.node.channel.gate = Gate();
        final offered = by.node.session.offer(document, [
          (edit: editAt(1), hash: RecordHash(List.filled(32, 1)), length: 10),
        ]);
        offered.ignore();
        await pumpEventQueue();
        by.node.files.holdRead!.complete();
        await pumpEventQueue();
        await by.send([TransportType.fileCancel, 0]);
        await pumpEventQueue();
        by.node.channel.gate = null;
        gate.release(10);
        await by.nextOf(TransportType.offer);
        await pumpEventQueue();
        expect(by.node.sentOf(TransportType.filePiece), isEmpty);
        expect(by.node.session.isEnded, isFalse);
      },
      timeout: short,
    );

    test('what crosses a file\'s end is let through', () async {
      await started();
      await by.send([TransportType.fileGrant, 0, 3]);
      for (var n = 0; n < 3; n++) {
        await by.nextOf(TransportType.filePiece);
      }
      // All sent: a cancel that crossed the last piece.
      await by.send([TransportType.fileCancel, 0]);
      await by.send(wanted(1, name, file.length));
      expect((await by.nextOf(TransportType.fileStart))[1], 1);
      expect(by.node.session.isEnded, isFalse);
    }, timeout: short);

    for (final (why, break_) in <(String, Future<void> Function())>[
      (
        'an ask past the cap',
        () => by.send(wanted(0, name, sizes.fileCap + 1)),
      ),
      (
        'an ask past the last piece',
        () => by.send(wanted(0, name, 5, from: 1)),
      ),
      ('an ask misshapen', () => by.send(wanted(0, name, 5).sublist(0, 61))),
      (
        'a second ask',
        () async {
          by.node.files.holdSize = Completer();
          await by.send(wanted(0, name, file.length));
          await by.send(wanted(1, name, file.length));
        },
      ),
      (
        'a third ask, after a cancel',
        () async {
          by.node.files.holdSize = Completer();
          await by.send(wanted(0, name, file.length));
          await by.send([TransportType.fileCancel, 0]);
          await by.send(wanted(1, name, file.length));
          await by.send(wanted(2, name, file.length));
        },
      ),
      (
        'a grant before the start',
        () async {
          by.node.files.holdSize = Completer();
          await by.send(wanted(0, name, file.length));
          await by.send([TransportType.fileGrant, 0, 1]);
        },
      ),
      (
        'a grant of five',
        () async {
          await started();
          await by.send([TransportType.fileGrant, 0, 5]);
        },
      ),
      (
        'grants past four',
        () async {
          by = Raw(files: Files());
          final big = bytesOf(10 * filePiece);
          name = await by.node.files.add(big);
          by.node.files
            ..cutAt = 0
            ..hangAtCut = true;
          await by.open();
          await by.send(wanted(0, name, big.length));
          await by.nextOf(TransportType.fileStart);
          await by.send([TransportType.fileGrant, 0, 3]);
          await by.send([TransportType.fileGrant, 0, 2]);
        },
      ),
      (
        'grants past the last piece',
        () async {
          await started();
          await by.send([TransportType.fileGrant, 0, 4]);
        },
      ),
      (
        'a grant of none',
        () async {
          await started();
          await by.send([TransportType.fileGrant, 0, 0]);
        },
      ),
      (
        'a grant for another file',
        () async {
          await started();
          await by.send([TransportType.fileGrant, 1, 1]);
        },
      ),
      (
        'a grant misshapen',
        () async {
          await started();
          await by.send([TransportType.fileGrant, 0]);
        },
      ),
      ('a cancel of nothing', () => by.send([TransportType.fileCancel, 0])),
      (
        'a cancel twice',
        () async {
          await started();
          await by.send([TransportType.fileCancel, 0]);
          await by.send([TransportType.fileCancel, 0]);
        },
      ),
      (
        'a cancel misshapen',
        () async {
          await started();
          await by.send([TransportType.fileCancel, 0, 0]);
        },
      ),
      (
        'two cancels after the end',
        () async {
          await by.send(wanted(0, name, 5));
          await by.nextOf(TransportType.fileStart);
          await by.send([TransportType.fileCancel, 0]);
          await by.send([TransportType.fileCancel, 0]);
        },
      ),
      (
        'five grants after the end',
        () async {
          await by.send(wanted(0, name, 5 + 0 * file.length));
          await by.nextOf(TransportType.fileStart);
          for (var i = 0; i < 5; i++) {
            await by.send([TransportType.fileGrant, 0, 1]);
          }
        },
      ),
    ]) {
      test('$why breaks the protocol', () async {
        await break_();
        expect(await by.ended, SessionEnd.protocolBroken);
      }, timeout: short);
    }
  });

  test(
    'a start for a file held whole, only being checked, breaks the protocol',
    () async {
      final by = Raw();
      await by.open();
      final file = bytesOf(2 * filePiece + 3);
      final hold = Completer<void>();
      final result = by.node.session.fetchFile(
        wantOf(await shaOf(file), file.length),
        _SlowHeld(file, hold.future),
      );
      await pumpEventQueue();
      // Never asked for: a start now can only be the other side's guess.
      await by.send([TransportType.fileStart, 0, 0]);
      expect(await by.ended, SessionEnd.protocolBroken);
      hold.complete();
      expect((await result).outcome, isNot(FileOutcome.notHeld));
    },
    timeout: short,
  );

  test('a start after a stall is let through', () async {
    final by = Raw();
    await by.open();
    final file = bytesOf(100);
    final result = by.node.session.fetchFile(
      wantOf(await shaOf(file), 100),
      Target(),
    );
    await by.nextOf(TransportType.fileWanted);
    expect((await result).outcome, FileOutcome.stalled);
    await by.nextOf(TransportType.fileCancel);
    await by.send([TransportType.fileStart, 0, 0]);
    await pumpEventQueue();
    expect(by.node.session.isEnded, isFalse);
    // But not twice.
    await by.send([TransportType.fileStart, 0, 0]);
    expect(await by.ended, SessionEnd.protocolBroken);
  }, timeout: short);

  test(
    'what a cancelled file may send is forgotten once the next starts',
    () async {
      final by = Raw();
      await by.open();
      final file = bytesOf(100);
      final want = wantOf(await shaOf(file), 100);
      expect(
        (await by.node.session.fetchFile(want, Target())).outcome,
        FileOutcome.stalled,
      );
      expect((await by.nextOf(TransportType.fileWanted))[1], 0);
      final next = by.node.session.fetchFile(want, Target());
      expect((await by.nextOf(TransportType.fileWanted))[1], 1);
      await by.send([TransportType.fileStart, 1, 0]);
      expect((await next).outcome, FileOutcome.notHeld);
      // The first file's start, late: past its time now.
      await by.send([TransportType.fileStart, 0, 0]);
      expect(await by.ended, SessionEnd.protocolBroken);
    },
    timeout: short,
  );

  group('receiving, the protocol', () {
    late Raw by;
    final file = bytesOf(3 * filePiece);
    late Future<FileResult> result;

    setUp(() async {
      by = Raw();
      await by.open();
      result = by.node.session.fetchFile(
        wantOf(await shaOf(file), file.length),
        Target(),
      );
      // Its end, however it comes, is the test's business.
      result.ignore();
      await by.nextOf(TransportType.fileWanted);
    });

    Future<FileSealer> start() async {
      final name = await fileName(key, await shaOf(file));
      final sealer = await FileSealer.start(key, name, file.length);
      await by.send([TransportType.fileStart, 0, 1, ...sealer.salt]);
      await by.nextOf(TransportType.fileGrant);
      return sealer;
    }

    test('what a cancelled file still sends is let through', () async {
      final sealer = await start();
      // A sink that fails: the file is cancelled with three pieces owed.
      // A piece changed on the way: cancelled with two more granted.
      final first = await sealer.sealNext(file.sublist(0, filePiece));
      await by.send([TransportType.filePiece, 0, 1, 2, 3, ...first.sublist(3)]);
      expect((await result).outcome, FileOutcome.badPiece);
      await by.nextOf(TransportType.fileCancel);
      for (var n = 1; n < 3; n++) {
        final piece = await sealer.sealNext(
          file.sublist(n * filePiece, (n + 1) * filePiece),
        );
        await by.send([TransportType.filePiece, 0, ...piece]);
      }
      await by.send([TransportType.fileFailed, 0]);
      await pumpEventQueue();
      expect(by.node.session.isEnded, isFalse);
    }, timeout: short);

    for (final (why, break_) in <(String, Future<void> Function())>[
      (
        'a piece before the start',
        () => by.send([TransportType.filePiece, 0, ...Uint8List(20)]),
      ),
      (
        'a start for another file',
        () => by.send([TransportType.fileStart, 1, 0]),
      ),
      (
        'a start twice',
        () async {
          await start();
          await by.send([TransportType.fileStart, 0, 0]);
        },
      ),
      (
        'a start misshapen',
        () => by.send([TransportType.fileStart, 0, 1, 1, 2]),
      ),
      ('a start held 2', () => by.send([TransportType.fileStart, 0, 2])),
      ('a short start', () => by.send([TransportType.fileStart, 0])),
      (
        'a piece not granted',
        () async {
          final sealer = await start();
          for (var n = 0; n < 4; n++) {
            final piece = await sealer.sealNext(
              file.sublist(n * filePiece, n < 2 ? (n + 1) * filePiece : null),
            );
            await by.send([TransportType.filePiece, 0, ...piece]);
            if (n == 2) break;
          }
          await by.send([TransportType.filePiece, 0, ...Uint8List(20)]);
        },
      ),
      (
        'a short piece',
        () async {
          await start();
          await by.send([TransportType.filePiece, 0, 1]);
        },
      ),
      (
        'a failure before the start',
        () => by.send([TransportType.fileFailed, 0]),
      ),
      (
        'a failure misshapen',
        () async {
          await start();
          await by.send([TransportType.fileFailed, 0, 0]);
        },
      ),
      (
        'more than a cancelled file was granted',
        () async {
          final sealer = await start();
          final first = await sealer.sealNext(file.sublist(0, filePiece));
          first[3] ^= 1;
          await by.send([TransportType.filePiece, 0, ...first]);
          await by.nextOf(TransportType.fileCancel);
          // Three were granted, one arrived: two may follow, not three.
          for (var i = 0; i < 3; i++) {
            await by.send([TransportType.filePiece, 0, ...Uint8List(20)]);
          }
        },
      ),
    ]) {
      test('$why breaks the protocol', () async {
        await break_();
        expect(await by.ended, SessionEnd.protocolBroken);
      }, timeout: short);
    }
  });

  test('pieces of a file and of a record take turns', () async {
    final big = EngramLimits(noteLimit: 1 << 17, fileCap: 1 << 22);
    const length = 5 * maxPieceData;
    expect(length, lessThanOrEqualTo(big.recordCap));
    final by = Raw(
      files: Files(),
      engramLimits: big,
      records: _OneRecord(bytesOf(length), chunk: maxPieceData),
    );
    // Each piece read whole, so each side's next is ready at once, and only
    // the turns keep one from going on alone.
    by.node.files.chunk = filePiece;
    final file = bytesOf(5 * filePiece);
    final name = await by.node.files.add(file);
    await by.open();
    // A file asked for and granted, and a record offered and granted.
    await by.send(wanted(0, name, file.length));
    await by.nextOf(TransportType.fileStart);
    final offered = by.node.session.offer(document, [
      (edit: editAt(1), hash: RecordHash(List.filled(32, 1)), length: length),
    ]);
    offered.ignore();
    await by.nextOf(TransportType.offer);
    await by.send([TransportType.fileGrant, 0, 4]);
    await by.send([TransportType.want, 1, 0, 0, 0, 0, 0, 0, 0]);
    await by.send([TransportType.grant, 0]);
    final order = <int>[];
    while (order.length < 9) {
      final message = (await by.raw.receive())!;
      if (message[0] == TransportType.piece ||
          message[0] == TransportType.filePiece) {
        order.add(message[0]);
      }
    }
    // Turn about, while both have pieces to send: none twice running.
    final both = order.take(8).toList();
    for (var i = 1; i < both.length; i++) {
      expect(both[i], isNot(both[i - 1]), reason: '$both');
    }
  }, timeout: short);

  test('the sender reads in less time than the receiver waits', () {
    expect(quick.fileReadTime < quick.stallTime, isTrue);
    const defaults = RecordLimits();
    expect(defaults.fileReadTime < defaults.stallTime, isTrue);
  });
}

/// One record's bytes, served for any edit.
final class _OneRecord implements RecordStore {
  _OneRecord(this.bytes, {this.chunk = 20000});

  final Uint8List bytes;
  final int chunk;

  @override
  Stream<List<int>> openRecord(engram, document, edit) async* {
    for (var at = 0; at < bytes.length; at += chunk) {
      yield Uint8List.sublistView(
        bytes,
        at,
        at + chunk < bytes.length ? at + chunk : bytes.length,
      );
    }
  }

  @override
  Future<void> save(engram, check, record) async {}
}

/// A sink whose writes may each be held, by what [hold] returns.
final class _Hanging implements FileTarget, FileSink {
  _Hanging(this._target, this._hold);

  final Target _target;
  final Future<void>? Function() _hold;

  @override
  int get held => _target.held;

  @override
  Stream<List<int>> readHeld(int length) => _target.readHeld(length);

  @override
  Future<FileSink> openAt(int keep) async {
    await _target.openAt(keep);
    return this;
  }

  @override
  Future<void> add(Uint8List bytes) async {
    if (_hold() case final wait?) await wait;
    await _target.add(bytes);
  }

  @override
  Future<void> close() => _target.close();
}

/// Holds [_file] whole, and reads it back only once [_hold] ends.
final class _SlowHeld implements FileTarget {
  _SlowHeld(this._file, this._hold);

  final Uint8List _file;
  final Future<void> _hold;

  @override
  int get held => _file.length;

  @override
  Stream<List<int>> readHeld(int length) async* {
    await _hold;
    yield Uint8List.sublistView(_file, 0, length);
  }

  @override
  Future<FileSink> openAt(int keep) => throw StateError('Not to be opened.');
}
