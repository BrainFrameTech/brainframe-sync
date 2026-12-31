// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

// The messages that move records over a connection, version 0
// (records-and-files.md, questions 3 and 5). Each is one sync message, its
// first byte saying which:
//
//   type  message  bytes after it
//   ----  -------  -----------------------------------------------------
//      1  hello    format version 1, note limit 4, file cap 8 (two
//                  big-endian halves): sent first by both sides; any
//                  difference closes the connection
//      2  offer    document 16, count 1 (1 to 64), then each entry: edit ID
//                  24, record hash 32, record length 4
//      3  want     8: one bit for each entry of the offer, first entry in
//                  the lowest bit of the first byte
//      4  grant    entry 1: "send it now"
//      5  piece    entry 1, then 1 to 65,516 bytes of that record
//      6  answer   entry 1, outcome 1, reason 1
//
// Finding what each side is missing (question 4, catch_up.dart):
//
//     10  buckets  256 bucket hashes of 32: sent once, after hello, by a
//                  side that will answer pulls
//     11  notes?   bucket 1, flag 1 (0, or 1 if a note follows), note 16
//                  (zeros if none): "your notes in it after this one"
//     12  notes    bucket 1, more 1 (0 or 1), count 2 (0 to 256), then each
//                  note: document 16, summary 32, in order of document,
//                  more only if count is at least 1
//     13  vector   document 16, count 2 (0 to 2,048), then each writer: peer
//                  16, clock 8, none twice: "offer me what's newer"
//     14  caught   document 16: every offer answering a 13 or a 19 is
//                  answered
//     15  heads?   document 16: "your heads of this note"
//     16  heads    document 16, more 1 (0, or 1 if over 256 and none sent),
//                  count 2 (0 to 256), then each head: edit ID 24, record
//                  hash 32, none twice
//     17  deps?    document 16, count 1 (1 to 64), then each edit ID 24:
//                  "what do these build on"
//     18  deps     document 16, count 2 (at least 1), then each answer: edit
//                  ID 24, held 1 (0 or 1), count 1 (0 if not held, at most
//                  128), then each dependency: edit ID 24, record hash 32.
//                  First the edits asked about, in order, then following on:
//                  each a dependency named earlier, none twice; as far as
//                  one message holds
//     19  offer?   document 16, count 1 (1 to 64), then each edit ID 24:
//                  "offer me these", answered by an offer and then 14
//
// Moving files (question 7, file_transfer.dart), sealed as file_seal.dart
// does; transfer is a number the receiver chooses for each file it asks for:
//
//      7  file?    transfer 1, key ID 16, file name 32, size 8, first piece 4
//                  (below the file's piece count): "send me this file"
//      8  start    transfer 1, held 1 (0 or 1), then salt 16 if held
//      9  fpiece   transfer 1, then the next piece sealed, 16 to 65,516
//     20  fgrant   transfer 1, count 1: that many more pieces, at most 4
//                  granted and not sent, none past the last
//     21  cancel   transfer 1: the receiver stops the file
//     22  failed   transfer 1: the sender couldn't go on
//
// Each direction carries one file at a time: an ask while one is being sent
// breaks the protocol, unless that one was cancelled, and then only one
// waits. What crosses a file's end is dropped, if it names the file just
// ended and is no more than it could be: its start, the pieces granted and
// a failure, after a cancel; four grants and a cancel, after the last piece
// or a failure. A piece that doesn't open stops that file alone.
//
// Each side has one pull waiting at a time: 11 is answered by 12, 15 by 16,
// 17 by 18, and 13 and 19 by offers and then 14. Anything else, or anything
// out of turn, breaks the protocol and
// closes the connection.
//
// Each direction carries one offer at a time. Its entries are wanted or not
// in one answer; those wanted are granted in order, at most 4 unanswered at
// once, each only once the receiver has room for it; they are sent in the
// order granted, one record at a time; and each gets one answer, once the
// app has saved it or it was refused. The offer ends with its last answer,
// and the next may follow.

import 'dart:typed_data';

import '../connection/connection.dart' show maxSyncMessage;
import '../crdt_types.dart';
import 'record_check.dart';
import 'record_format.dart';

/// The most entries in one offer.
const maxOfferEntries = 64;

/// The most records granted and not yet answered on a connection, in each
/// direction.
const maxUnanswered = 4;

/// The bytes of an offer's entry.
const offerEntryLength = OperationId.byteLength + RecordHash.length + 4;

/// What a sender offers: an edit, the hash of its record, and the record's
/// length, which the receiver needs to find room for it.
typedef OfferEntry = ({OperationId edit, RecordHash hash, int length});

/// Why a record offered was refused.
enum Refusal {
  /// The receiver checked it and rejected it: see [Refused.reason].
  rejected,

  /// It arrived, but isn't the record offered: another edit, note or hash.
  notAsOffered,

  /// The app didn't save it in time, or failed to.
  notSaved,

  /// The app didn't answer a question about it in time.
  unanswered,

  /// It stopped arriving, or arrived too slowly, so the receiver dropped
  /// it. The connection stays up.
  stalled,

  /// Refused earlier on this connection, so not offered again.
  refusedBefore,
}

/// What became of one entry of an offer.
sealed class RecordAnswer {
  const RecordAnswer();
}

/// The receiver didn't want it: it holds the edit already, the record is on
/// its way from another device, it is larger than the receiver could ever
/// take, or its app couldn't say in time what it holds.
final class NotWanted extends RecordAnswer {
  /// The answer.
  const NotWanted();

  @override
  bool operator ==(Object other) => other is NotWanted;

  @override
  int get hashCode => 0;

  @override
  String toString() => 'NotWanted()';
}

/// The receiver has it now, stored by its app, with this verdict.
final class Stored extends RecordAnswer {
  /// Stored with [verdict], for [reason].
  const Stored(this.verdict, this.reason);

  /// What the receiver thinks of it.
  final Verdict verdict;

  /// Why.
  final VerdictReason reason;

  @override
  bool operator ==(Object other) =>
      other is Stored && other.verdict == verdict && other.reason == reason;

  @override
  int get hashCode => Object.hash(verdict, reason);

  @override
  String toString() => 'Stored(${verdict.name}, ${reason.name})';
}

/// The receiver hasn't got it, and it isn't offered again on this
/// connection.
final class Refused extends RecordAnswer {
  /// Refused as [refusal], with the verdict's [reason] if it was rejected.
  const Refused(this.refusal, [this.reason]);

  /// Why.
  final Refusal refusal;

  /// For [Refusal.rejected], the reason given.
  final VerdictReason? reason;

  @override
  bool operator ==(Object other) =>
      other is Refused && other.refusal == refusal && other.reason == reason;

  @override
  int get hashCode => Object.hash(refusal, reason);

  @override
  String toString() =>
      'Refused(${refusal.name}${reason == null ? '' : ', ${reason!.name}'})';
}

/// Message types.
abstract final class TransportType {
  /// Each side's format and limits, sent first.
  static const hello = 1;

  /// Records the sender has, a few at a time.
  static const offer = 2;

  /// Which of an offer the receiver wants.
  static const want = 3;

  /// "Send it now", for one wanted record.
  static const grant = 4;

  /// Part of a record granted.
  static const piece = 5;

  /// What became of a record sent.
  static const answer = 6;

  /// An ask for a file.
  static const fileWanted = 7;

  /// Whether the file asked for is held, and its salt.
  static const fileStart = 8;

  /// A sealed piece of a file.
  static const filePiece = 9;

  /// Every bucket's hash.
  static const buckets = 10;

  /// An ask for a page of a bucket's notes.
  static const notesWanted = 11;

  /// A page of a bucket's notes.
  static const notes = 12;

  /// A note's version vector: an ask for what is newer.
  static const vector = 13;

  /// The end of what answers a vector, or an ask for an offer.
  static const caughtUp = 14;

  /// An ask for a note's heads.
  static const headsWanted = 15;

  /// A note's heads.
  static const heads = 16;

  /// An ask for what some edits build on.
  static const dependenciesWanted = 17;

  /// What some edits build on.
  static const dependencies = 18;

  /// An ask to offer some edits.
  static const offerThese = 19;

  /// More pieces of a file granted.
  static const fileGrant = 20;

  /// The receiver stops a file.
  static const fileCancel = 21;

  /// The sender couldn't go on with a file.
  static const fileFailed = 22;
}

/// A 32-bit half of a 64-bit number: 2 to the power 32.
const _half = 0x100000000;

/// Writes [value], 0 or more, as 8 big-endian bytes at [offset] of [bytes]:
/// the high 32 bits, then the low 32. `ByteData.setUint64` would do it in
/// one, but isn't there when Dart is compiled to JavaScript for the web.
void setUint64(ByteData bytes, int offset, int value) => bytes
  ..setUint32(offset, value ~/ _half)
  ..setUint32(offset + 4, value % _half);

/// Reads the 8 big-endian bytes at [offset] of [bytes] that [setUint64]
/// wrote.
int getUint64(ByteData bytes, int offset) =>
    bytes.getUint32(offset) * _half + bytes.getUint32(offset + 4);

/// The most bytes of a record in one piece: a sync message less its type
/// and entry.
const maxPieceData = maxSyncMessage - 2;

// The wire's codes, in a fixed order: a code is its place in its list.
// test/records/record_transport_test.dart pins them.

/// The verdicts a stored answer may carry, by code.
const storedVerdicts = [
  Verdict.accepted,
  Verdict.quarantined,
  Verdict.pending,
  Verdict.duplicate,
  Verdict.conflicting,
];

/// The refusals an answer may carry, by code after the stored verdicts. A
/// refusal of [Refusal.refusedBefore] is never sent.
const sentRefusals = [
  Refusal.rejected,
  Refusal.notAsOffered,
  Refusal.notSaved,
  Refusal.unanswered,
  Refusal.stalled,
];

/// Every reason, by code.
const reasonCodes = [
  VerdictReason.checksOut,
  VerdictReason.unknownFormat,
  VerdictReason.malformed,
  VerdictReason.wrongEngram,
  VerdictReason.tooLarge,
  VerdictReason.unknownSigner,
  VerdictReason.notAWriter,
  VerdictReason.removedWriter,
  VerdictReason.badSignature,
  VerdictReason.bodyAltered,
  VerdictReason.cannotDecrypt,
  VerdictReason.malformedChange,
  VerdictReason.changeMismatch,
  VerdictReason.unknownKey,
  VerdictReason.unknownSchema,
  VerdictReason.alreadyHeld,
  VerdictReason.editDiffers,
  VerdictReason.dependencyDiffers,
  VerdictReason.dependenciesMissing,
];

/// The outcome and reason bytes for [answer], which mustn't be [NotWanted]
/// or [Refusal.refusedBefore].
(int, int) encodeAnswer(RecordAnswer answer) => switch (answer) {
  Stored(:final verdict, :final reason) => (
    storedVerdicts.indexOf(verdict),
    reasonCodes.indexOf(reason),
  ),
  Refused(:final refusal, :final reason) => (
    storedVerdicts.length + sentRefusals.indexOf(refusal),
    reason == null ? 0 : reasonCodes.indexOf(reason),
  ),
  NotWanted() => throw ArgumentError.value(answer, 'answer', 'is never sent'),
};

/// The answer [outcome] and [reason] stand for, or null if they don't.
RecordAnswer? decodeAnswer(int outcome, int reason) {
  if (reason >= reasonCodes.length) return null;
  final why = reasonCodes[reason];
  if (outcome < storedVerdicts.length) {
    return Stored(storedVerdicts[outcome], why);
  }
  final refusal = outcome - storedVerdicts.length;
  if (refusal >= sentRefusals.length) return null;
  return switch (sentRefusals[refusal]) {
    Refusal.rejected => Refused(Refusal.rejected, why),
    final other => reason == 0 ? Refused(other) : null,
  };
}
