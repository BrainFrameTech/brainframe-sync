// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

// What the record tests share: a fake app, and the engram, note and writer
// they use.

import 'dart:async';
import 'dart:typed_data';

import 'package:brainframe_sync/src/connection/ensemble_id.dart';
import 'package:brainframe_sync/src/crdt_types.dart';
import 'package:brainframe_sync/src/records/document_id.dart';
import 'package:brainframe_sync/src/records/engram_limits.dart';
import 'package:brainframe_sync/src/records/record_check.dart';
import 'package:brainframe_sync/src/records/record_format.dart';
import 'package:brainframe_sync/src/records/record_keys.dart';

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

  /// What the app holds; two fakes may share one, as one app behind two
  /// connections.
  var records = <OperationId, RecordHash>{};
  Completer<void>? hold;
  Completer<void>? holdSigner;
  Duration? keyDelay;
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
    await holdSigner?.future;
    return signers[writer];
  }

  @override
  Future<EngramKey?> engramKey(EnsembleId engram, KeyId id) async {
    await _wait();
    if (keyDelay case final delay?) await Future<void>.delayed(delay);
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
