// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:async';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import '../connection/ensemble_id.dart';
import '../connection/limits.dart';
import '../crdt_types.dart';
import 'document_id.dart';
import 'engram_limits.dart';
import 'record_format.dart';
import 'record_keys.dart';

/// What the app says about a record's signer.
enum WriterStanding {
  /// A member who may write.
  writer,

  /// A member who may only read: its records are refused.
  reader,

  /// A member removed: its records are refused (until removal sets, N92).
  removed,
}

/// A signer the app knows: its signing key, and what it may do.
typedef Signer = ({SigningKey key, WriterStanding standing});

/// The app's answers about records. This package keeps no records, keys or
/// membership: it asks.
abstract interface class RecordPolicy {
  /// The signing key and standing of [writer] in [engram], or null if it is
  /// nobody the app knows.
  Future<Signer?> signerOf(EnsembleId engram, PeerId writer);

  /// The engram key known as [id], or null if this device doesn't have it
  /// yet.
  Future<EngramKey?> engramKey(EnsembleId engram, KeyId id);

  /// For each of [edits] to [document], in order, the hash of the record the
  /// app holds under it, or null if it holds none. At most [maxDependencies]
  /// + 1 are asked about at once: a record and what it builds on.
  ///
  /// An edit ID is only unique within a note: a device writes every note
  /// under one peer ID, and two notes edited in the same millisecond share
  /// one.
  Future<List<RecordHash?>> held(
    EnsembleId engram,
    DocumentId document,
    List<OperationId> edits,
  );
}

/// What this device thinks of a record (CLAUDE.md, "Report, don't act").
enum Verdict {
  /// Everything checks out.
  accepted,

  /// It may be fine, but can't be checked yet: keep it, and check it again
  /// later.
  quarantined,

  /// It checks out, but something it builds on isn't held yet.
  pending,

  /// The same record is already held.
  duplicate,

  /// Another version of an edit exists: 06's sign of a removed or misbehaving
  /// peer.
  conflicting,

  /// Refused.
  rejected,
}

/// Why, in more detail.
enum VerdictReason {
  /// Accepted: every check passed.
  checksOut,

  /// Rejected: not an edit record in format 0, so nothing could be checked.
  unknownFormat,

  /// Rejected: its header isn't in its one valid form.
  malformed,

  /// Rejected: it names another engram than the connection's.
  wrongEngram,

  /// Rejected: its body is larger than the engram allows.
  tooLarge,

  /// Rejected: its signer is nobody the app knows.
  unknownSigner,

  /// Rejected: its signer may only read.
  notAWriter,

  /// Rejected: its signer was removed.
  removedWriter,

  /// Rejected: the signature isn't the signer's over this header.
  badSignature,

  /// Rejected: the body isn't the one the header names.
  bodyAltered,

  /// Rejected: the body doesn't open with the key it names.
  cannotDecrypt,

  /// Rejected: what the body holds isn't a change.
  malformedChange,

  /// Rejected: the change's ID or dependencies aren't the header's.
  changeMismatch,

  /// Quarantined: sealed with a key this device doesn't have yet.
  unknownKey,

  /// Quarantined: a change in a schema this device doesn't know.
  unknownSchema,

  /// Duplicate: this record is already held.
  alreadyHeld,

  /// Conflicting: another record is held under its edit ID.
  editDiffers,

  /// Conflicting: an edit it builds on is held under another hash.
  dependencyDiffers,

  /// Pending: edits it builds on aren't held yet.
  dependenciesMissing,
}

/// The verdict on one record, and what was learned about it.
final class RecordCheck {
  RecordCheck._(
    this.verdict,
    this.reason, {
    this.header,
    this.hash,
    this.change,
    this.missing = const [],
    this.differing,
  });

  /// What this device thinks of it.
  final Verdict verdict;

  /// Why.
  final VerdictReason reason;

  /// Its header, if it could be read. Trusted only if the signature checked,
  /// which every verdict but [Verdict.rejected] means.
  final RecordHeader? header;

  /// Its hash, which records that build on it name, once its signature
  /// checked.
  final RecordHash? hash;

  /// The change it carries, if accepted, pending or conflicting over a
  /// dependency.
  final Change? change;

  /// For [VerdictReason.dependenciesMissing], the edits not held.
  final List<OperationId> missing;

  /// For conflicting records, the edit held under another hash.
  final OperationId? differing;

  @override
  String toString() => 'RecordCheck(${verdict.name}, ${reason.name})';
}

/// The app didn't answer a question about a record in time, or failed, or
/// too many questions were waiting: the record counts as not received.
final class RecordCheckUnanswered implements Exception {
  /// For [reason].
  const RecordCheckUnanswered(this.reason);

  /// For people.
  final String reason;

  @override
  String toString() => 'RecordCheckUnanswered: $reason';
}

/// Checks edit records, cheapest checks first, and gives each a verdict.
///
/// The signature is checked before anything is decrypted, so a forged record
/// costs one signature. The app is asked at most three questions a record,
/// each within [ConnectionLimits.handshakeTime], with at most
/// [ConnectionLimits.appQuestions] waiting across every check.
final class RecordChecker {
  /// Checks with the app's policy; errors it raises go to `onAppError`.
  RecordChecker({
    required this._policy,
    required this._onAppError,
    this.limits = const ConnectionLimits(),
    this.bigRecord = defaultBigRecord,
  });

  /// Records larger than this, in bytes, are checked one at a time.
  static const defaultBigRecord = 1 << 20;

  final RecordPolicy _policy;
  final void Function(Object error, StackTrace stack) _onAppError;

  /// The limits on the app's answers.
  final ConnectionLimits limits;

  /// Records larger than this are checked one at a time, across every
  /// connection: opening one briefly takes some five times its size, so a
  /// full-size record peaks at about 17 MiB, and several at once would not
  /// fit a small device.
  final int bigRecord;

  Future<void> _bigTurn = Future.value();

  var _waiting = 0;

  /// Questions to the app not yet answered, those given up on included.
  int get waiting => _waiting;

  /// Checks [record], which arrived on a connection for [engram], whose
  /// sizes are [engramLimits].
  ///
  /// Throws [RecordCheckUnanswered] if the app couldn't answer in time.
  Future<RecordCheck> check(
    Uint8List record, {
    required EnsembleId engram,
    required EngramLimits engramLimits,
  }) async {
    if (record.length <= bigRecord) {
      return _check(record, engram: engram, engramLimits: engramLimits);
    }
    final previous = _bigTurn;
    final done = Completer<void>();
    _bigTurn = done.future;
    await previous;
    try {
      return await _check(record, engram: engram, engramLimits: engramLimits);
    } finally {
      done.complete();
    }
  }

  Future<RecordCheck> _check(
    Uint8List record, {
    required EnsembleId engram,
    required EngramLimits engramLimits,
  }) async {
    RecordCheck rejected(VerdictReason why, [RecordHeader? header]) =>
        RecordCheck._(Verdict.rejected, why, header: header);

    // The layout, with nothing trusted yet.
    final RecordHeader header;
    try {
      final length = RecordHeader.lengthOf(record);
      if (length == null || length > record.length) {
        return rejected(VerdictReason.malformed);
      }
      header = RecordHeader.parse(Uint8List.sublistView(record, 0, length));
    } on HeaderException catch (problem) {
      return rejected(switch (problem.problem) {
        HeaderProblem.unknownFormat => VerdictReason.unknownFormat,
        HeaderProblem.malformed => VerdictReason.malformed,
      });
    }
    if (header.engram != engram) {
      return rejected(VerdictReason.wrongEngram, header);
    }
    if (header.bodyLength > engramLimits.bodyCap) {
      return rejected(VerdictReason.tooLarge, header);
    }
    if (record.length != header.length + header.bodyLength) {
      return rejected(VerdictReason.malformed, header);
    }
    final sealed = Uint8List.sublistView(record, header.length);

    // Who signed it, and whether it is theirs.
    final signer = await _ask(
      () => _policy.signerOf(engram, header.edit.peerId),
    );
    if (signer == null) return rejected(VerdictReason.unknownSigner, header);
    if (!await verifySignature(
      [...signingContext, ...header.signed],
      header.signature,
      signer.key,
    )) {
      return rejected(VerdictReason.badSignature, header);
    }
    // Only now is it known who wrote it, so only now is their standing told.
    switch (signer.standing) {
      case WriterStanding.reader:
        return rejected(VerdictReason.notAWriter, header);
      case WriterStanding.removed:
        return rejected(VerdictReason.removedWriter, header);
      case WriterStanding.writer:
    }
    if (RecordHash((await Sha256().hash(sealed)).bytes) != header.bodyHash) {
      return rejected(VerdictReason.bodyAltered, header);
    }
    final hash = RecordHash((await Sha256().hash(header.signed)).bytes);
    RecordCheck verdict(
      Verdict verdict,
      VerdictReason why, {
      Change? change,
      List<OperationId> missing = const [],
      OperationId? differing,
    }) => RecordCheck._(
      verdict,
      why,
      header: header,
      hash: hash,
      change: change,
      missing: missing,
      differing: differing,
    );

    // What is held already, of it and what it builds on: one question.
    final edits = [header.edit, for (final d in header.dependencies) d.edit];
    final held = await this.held(engram, header.document, edits);
    if (held[0] case final mine?) {
      return mine == hash
          ? verdict(Verdict.duplicate, VerdictReason.alreadyHeld)
          : verdict(
              Verdict.conflicting,
              VerdictReason.editDiffers,
              differing: header.edit,
            );
    }

    // What it holds.
    final key = await _ask(() => _policy.engramKey(engram, header.keyId));
    if (key == null) {
      return verdict(Verdict.quarantined, VerdictReason.unknownKey);
    }
    final Uint8List body;
    try {
      body = Uint8List.fromList(
        await Xchacha20.poly1305Aead().decrypt(
          SecretBox(
            Uint8List.sublistView(sealed, 0, sealed.length - tagLength),
            nonce: header.nonce,
            mac: Mac(Uint8List.sublistView(sealed, sealed.length - tagLength)),
          ),
          secretKey: SecretKey(key.secret),
          aad: header.associated,
        ),
      );
    } on SecretBoxAuthenticationError {
      return rejected(VerdictReason.cannotDecrypt, header);
    }
    if (body.isEmpty) return rejected(VerdictReason.malformedChange, header);
    if (body[0] != changeSchema) {
      return verdict(Verdict.quarantined, VerdictReason.unknownSchema);
    }
    final ids = _changeIds(body);
    if (ids == null) return rejected(VerdictReason.malformedChange, header);
    final Change change;
    try {
      change = Change.fromBytes(body);
    } on Object {
      return rejected(VerdictReason.malformedChange, header);
    }
    final named = {for (final d in header.dependencies) d.edit};
    if (ids.edit != header.edit ||
        change.id != header.edit ||
        ids.dependencies.length != named.length ||
        !ids.dependencies.every(named.contains) ||
        change.deps.length != named.length ||
        !change.deps.every(named.contains)) {
      return rejected(VerdictReason.changeMismatch, header);
    }

    // What it builds on.
    final missing = <OperationId>[];
    for (var i = 0; i < header.dependencies.length; i++) {
      final dependency = header.dependencies[i];
      final have = held[i + 1];
      if (have == null) {
        missing.add(dependency.edit);
      } else if (have != dependency.hash) {
        return verdict(
          Verdict.conflicting,
          VerdictReason.dependencyDiffers,
          change: change,
          differing: dependency.edit,
        );
      }
    }
    if (missing.isNotEmpty) {
      return verdict(
        Verdict.pending,
        VerdictReason.dependenciesMissing,
        change: change,
        missing: missing,
      );
    }
    return verdict(Verdict.accepted, VerdictReason.checksOut, change: change);
  }

  /// What the app holds under each of [edits] to [document], asked within
  /// the same limits as the questions about a record.
  ///
  /// Throws [RecordCheckUnanswered] if the app couldn't answer in time, or
  /// answered about another number of edits.
  Future<List<RecordHash?>> held(
    EnsembleId engram,
    DocumentId document,
    List<OperationId> edits,
  ) async {
    final held = await _ask(() => _policy.held(engram, document, edits));
    if (held.length != edits.length) {
      throw RecordCheckUnanswered(
        'The app answered about ${held.length} edits, not ${edits.length}.',
      );
    }
    return held;
  }

  /// The engram key known as [id], asked within the same limits as the
  /// questions about a record; null if this device doesn't hold it.
  ///
  /// Throws [RecordCheckUnanswered] if the app couldn't answer in time.
  Future<EngramKey?> engramKey(EnsembleId engram, KeyId id) =>
      _ask(() => _policy.engramKey(engram, id));

  // Asks the app, within the time and the number waiting allowed. A question
  // given up on still counts until the app answers it.
  Future<T> _ask<T>(Future<T> Function() question) async {
    if (_waiting >= limits.appQuestions) {
      throw const RecordCheckUnanswered('Too many questions are waiting.');
    }
    _waiting++;
    final asked = Future.sync(question);
    unawaited(
      asked.then((_) {}, onError: (_) {}).whenComplete(() => _waiting--),
    );
    try {
      return await asked.timeout(limits.handshakeTime);
    } on TimeoutException {
      throw const RecordCheckUnanswered('The app didn\'t answer in time.');
    } on Object catch (error, stack) {
      _onAppError(error, stack);
      throw RecordCheckUnanswered('The app failed: $error');
    }
  }
}

/// The edit ID and dependencies at the start of a change in schema 2, read
/// with every length checked, or null if they can't be: `crdt_lf`'s own
/// reader multiplies a count it hasn't bounded.
({OperationId edit, List<OperationId> dependencies})? _changeIds(
  Uint8List body,
) {
  var at = 1;
  int? varint(int most) {
    var value = 0;
    for (var shift = 0; shift < 7 * most; shift += 7) {
      if (at >= body.length) return null;
      final byte = body[at++];
      value |= (byte & 0x7f) << shift;
      if (byte & 0x80 == 0) return value;
    }
    return null;
  }

  final count = varint(2);
  if (count == null || count > maxDependencies) return null;
  final idsEnd = at + (1 + count) * OperationId.byteLength;
  if (idsEnd > body.length) return null;
  final edit = OperationId.fromUint8List(body, offset: at);
  final dependencies = [
    for (var i = 1; i <= count; i++)
      OperationId.fromUint8List(body, offset: at + i * OperationId.byteLength),
  ];
  at = idsEnd;
  final payload = varint(5);
  if (payload == null || at + payload != body.length) return null;
  return (edit: edit, dependencies: dependencies);
}
