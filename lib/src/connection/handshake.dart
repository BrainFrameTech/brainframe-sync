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

/// Calls the [members] of [ensemble] as [local], over [input] and [output].
///
/// Returns null if the call fails, whatever the reason: no answer, the stream
/// ending, or an answer that no member sent. Throws an [ArgumentError] if
/// [members] names none but [local], or more than [knockSlots].
Future<ProvedPeer?> callPeer({
  required ByteReader input,
  required Sink<List<int>> output,
  required ConnectionKeyPair local,
  required EnsembleId ensemble,
  required Iterable<ConnectionKey> members,
}) async {
  final knock = await Knock.start(
    local: local,
    ensemble: ensemble,
    members: members,
  );
  output.add(knock.message);
  final answer = await input.read(answerLength);
  if (answer == null) return null;
  final ({ConnectionKey remote, NoiseSession session}) found;
  try {
    found = await knock.finish(answer);
  } on NoiseException {
    return null;
  }
  // Proves the call is live, not recorded. It carries nothing.
  output.add(await found.session.encrypt(const []));
  return ProvedPeer._(ensemble, local, found.remote, found.session);
}

/// Answers a call over [input] and [output], for any of this device's
/// [engrams] that the [policy] lets the caller reach.
///
/// Errors from [policy] pass through, since they are the app's.
///
/// Returns null, having sent nothing, if the call is refused: a stranger,
/// a removed member, a knock meant for another peer or ensemble, random bytes,
/// or the stream ending. A caller that gets an answer is proved only when its
/// next message can be read, since a recorded knock can be sent again. Until
/// then, nothing about it is returned.
Future<({ProvedPeer peer, Standing standing})?> answerCall({
  required ByteReader input,
  required Sink<List<int>> output,
  required Iterable<LocalEngram> engrams,
  required ConnectionPolicy policy,
}) async {
  final knock = await input.read(knockLength);
  if (knock == null) return null;
  final match = await readKnock(knock, engrams);
  if (match == null) return null;
  final standing = await policy.standingOf(match.ensemble, match.call.caller);
  if (standing == Standing.stranger) return null;

  final (:session, :message) = await match.call.answer();
  output.add(message);
  final confirm = await input.read(confirmLength);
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
