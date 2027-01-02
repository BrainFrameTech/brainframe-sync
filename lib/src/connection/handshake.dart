// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

/// One call, from the knock to a connection whose other end is proved.
///
/// Both ends run over any byte stream, so tests need no sockets. Neither sets a
/// deadline or closes anything: whoever runs them does both, which also ends a
/// read that is waiting.
library;

import 'dart:async';
import 'dart:typed_data';

import 'byte_reader.dart';
import 'connection_key.dart';
import 'connection_policy.dart';
import 'ensemble_id.dart';
import 'knock.dart';
import 'noise.dart';

/// A peer at the other end of a connection, which has proved it holds [remote].
final class ProvedPeer {
  ProvedPeer._(this.ensemble, this.local, this.remote, this.session);

  /// The ensemble the connection is for.
  final EnsembleId ensemble;

  /// This device's key for that ensemble.
  final ConnectionKeyPair local;

  /// The other peer's key.
  final ConnectionKey remote;

  /// The encrypted conversation with it.
  final NoiseSession session;
}

/// Calls the [targets], over [input] and [output], and connects to the one
/// that answers.
///
/// The targets may be in different ensembles, and the peer answers for one of
/// them only. Returns null if the call fails, whatever the reason: no answer,
/// the stream ending, or an answer that no target sent. Throws an
/// [ArgumentError] if no target names a peer other than itself, or more than
/// [knockSlots] do.
///
/// [knock], if given, is the knock for the [targets], made before the line
/// opened: the other side gives a caller only so long for it.
Future<ProvedPeer?> callPeer({
  required ByteReader input,
  required Sink<List<int>> output,
  required Iterable<KnockTarget> targets,
  Knock? knock,
}) async {
  knock ??= await Knock.start(targets);
  output.add(knock.message);
  final answer = await input.read(answerLength);
  if (answer == null) return null;
  final KnockAnswer found;
  try {
    found = await knock.finish(answer);
  } on NoiseException {
    return null;
  }
  // Proves the call is live, not recorded. It carries nothing.
  output.add(await found.session.encrypt(const []));
  return ProvedPeer._(found.ensemble, found.local, found.remote, found.session);
}

/// Answers a call over [input] and [output], for one of this device's
/// [engrams] that the [policy] lets the caller reach.
///
/// A knock may be for several of them. The policy is asked about each match in
/// turn, and the first that isn't a stranger is answered. With [connected],
/// a match for an engram already connected to that caller is answered only if
/// no other is left: that call then ends as a duplicate once proved, rather
/// than as a failure, which a caller can't avoid when both ends call at once.
///
/// The work between reading the knock and sending the answer runs inside
/// [compute], so whoever runs this can let one call compute at a time without
/// letting a silent caller hold the others up. [compute] may return null to
/// give the call up. By default the work runs at once.
///
/// Once [givenUp] completes, the work stops at its next step, so a call given
/// up doesn't keep the app or the processor busy.
///
/// Errors from [policy] pass through, since they are the app's.
///
/// Returns null, having sent nothing, if the call is refused: a stranger,
/// a removed member, a knock meant for another peer or ensemble, random bytes,
/// or the stream ending. A caller that gets an answer is proved only when its
/// next message can be read, since a recorded knock can be sent again. Until
/// then, nothing about it is returned.
///
/// Each of the caller's messages must arrive within [callerTime] of being
/// due, or the call is refused: a caller that says nothing holds a place
/// only so long.
Future<({ProvedPeer peer, Standing standing})?> answerCall({
  required ByteReader input,
  required Sink<List<int>> output,
  required Iterable<LocalEngram> engrams,
  required ConnectionPolicy policy,
  Compute compute = _atOnce,
  bool Function(EnsembleId ensemble, ConnectionKey caller)? connected,
  Future<void>? givenUp,
  Duration? callerTime,
}) async {
  var over = false;
  unawaited(givenUp?.then((_) => over = true));
  // Null if the caller took too long, or the call was given up.
  Future<Uint8List?> read(int length) async {
    final bytes = input.read(length);
    if (callerTime == null) return bytes;
    final late = Completer<Uint8List?>();
    final timer = Timer(callerTime, () => late.complete(null));
    unawaited(
      givenUp?.then((_) {
        if (!late.isCompleted) late.complete(null);
      }),
    );
    try {
      return await Future.any([bytes, late.future]);
    } finally {
      timer.cancel();
    }
  }

  final knock = await read(knockLength);
  if (knock == null) return null;
  final answered = await compute(() async {
    ({KnockMatch match, Standing standing})? chosen;
    ({KnockMatch match, Standing standing})? duplicate;
    final matches = await readKnock(knock, engrams);
    for (final match in matches) {
      if (over) return null;
      final standing = await policy.standingOf(
        match.ensemble,
        match.call.caller,
      );
      if (standing == Standing.stranger) continue;
      if (connected?.call(match.ensemble, match.call.caller) ?? false) {
        duplicate ??= (match: match, standing: standing);
        continue;
      }
      chosen = (match: match, standing: standing);
      break;
    }
    chosen ??= duplicate;
    if (chosen == null || over) return null;
    final (:session, :message) = await chosen.match.call.answer();
    return (
      match: chosen.match,
      standing: chosen.standing,
      session: session,
      message: message,
    );
  });
  if (answered == null) return null;
  final (:match, :standing, :session, :message) = answered;

  output.add(message);
  final confirm = await read(confirmLength);
  if (confirm == null) return null;
  try {
    await session.decrypt(confirm);
  } on NoiseException {
    return null;
  }
  return (
    peer: ProvedPeer._(match.ensemble, match.local, match.call.caller, session),
    standing: standing,
  );
}

/// Runs the costly part of answering a call, or returns null to give it up.
typedef Compute =
    Future<R?> Function<R extends Object>(Future<R?> Function() work);

Future<R?> _atOnce<R extends Object>(Future<R?> Function() work) => work();
