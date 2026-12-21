// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

/// The first step of a call: a fixed-size knock for several members at once.
///
/// A discovered address doesn't say which member is there, or of which engram,
/// and the handshake needs one key. So a caller sends [knockSlots] first
/// messages together, each for a different member, of any of its engrams, and
/// the peer answers one it can read (docs/design/connection.md, decision 5).
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'connection_key.dart';
import 'ensemble_id.dart';
import 'noise.dart';

/// The version of the connection protocol, mixed into every handshake.
///
/// Peers with different versions fail to connect, just as strangers do.
const connectionVersion = 0;

/// How many first messages a knock holds.
const knockSlots = 8;

/// The size of one first message: a one-time key, the caller's key and an
/// empty payload, each of the last two with its tag.
const knockSlotLength = ConnectionKey.length * 2 + noiseTagLength * 2;

/// The size of a whole knock.
const knockLength = knockSlots * knockSlotLength;

/// The size of the answer: a one-time key and an empty payload with its tag.
const answerLength = ConnectionKey.length + noiseTagLength;

/// The size of the caller's first encrypted message, which proves the call is
/// live rather than recorded. It carries nothing.
const confirmLength = noiseTagLength;

final _label = ascii.encode('brainframe-sync connection');

/// What both ends mix into the handshake for [ensemble]: a label, the
/// [connectionVersion] and the ID. It is never sent.
Uint8List prologueFor(EnsembleId ensemble) => Uint8List.fromList([
  ..._label,
  connectionVersion,
  ensemble.bytes.length,
  ...ensemble.bytes,
]);

/// A member a knock is for: [remote], in [ensemble], called as [local], this
/// device's key for that ensemble.
typedef KnockTarget = ({
  EnsembleId ensemble,
  ConnectionKeyPair local,
  ConnectionKey remote,
});

/// The member that answered a knock, and the conversation with it.
typedef KnockAnswer = ({
  EnsembleId ensemble,
  ConnectionKeyPair local,
  ConnectionKey remote,
  NoiseSession session,
});

/// A caller's knock, waiting for an answer.
final class Knock {
  Knock._(this._calls, this.message);

  /// Builds a knock for the [targets], which may be in different ensembles.
  ///
  /// A target whose remote key is its own local one is left out, since a peer
  /// never calls itself, and so are repeats. Throws an [ArgumentError] if no
  /// target is left, or more than [knockSlots]: more need more than one call.
  static Future<Knock> start(Iterable<KnockTarget> targets) async {
    final chosen = <(EnsembleId, ConnectionKey), KnockTarget>{
      for (final target in targets)
        if (target.remote != target.local.publicKey)
          (target.ensemble, target.remote): target,
    };
    if (chosen.isEmpty || chosen.length > knockSlots) {
      throw ArgumentError.value(
        chosen.length,
        'targets',
        'must name from 1 to $knockSlots peers other than local',
      );
    }
    final calls = [
      for (final target in chosen.values)
        (
          target: target,
          call: await IkInitiator.start(
            local: target.local,
            remote: target.remote,
            prologue: prologueFor(target.ensemble),
          ),
        ),
    ];
    final slots = [
      for (final call in calls) call.call.message,
      for (var i = calls.length; i < knockSlots; i++) await _filler(),
    ]..shuffle(_random);
    return Knock._(calls, Uint8List.fromList([for (final s in slots) ...s]));
  }

  final List<({KnockTarget target, IkInitiator call})> _calls;
  var _finished = false;

  /// The knock, [knockLength] bytes, to send to the other peer.
  final Uint8List message;

  /// Reads the [answer], which doesn't say which member sent it, so it is
  /// tried against each one.
  ///
  /// Can be called once. Throws a [NoiseException] if no member sent it.
  Future<KnockAnswer> finish(Uint8List answer) async {
    if (_finished) throw StateError('This knock is already finished.');
    _finished = true;
    for (final (:target, :call) in _calls) {
      try {
        final (:session, payload: _) = await call.finish(answer);
        return (
          ensemble: target.ensemble,
          local: target.local,
          remote: target.remote,
          session: session,
        );
      } on NoiseException {
        continue;
      }
    }
    throw const NoiseException();
  }
}

/// An engram on this device, as a call might be meant for it.
typedef LocalEngram = ({EnsembleId ensemble, ConnectionKeyPair key});

/// A knock that one of this device's engrams can read.
typedef KnockMatch = ({
  EnsembleId ensemble,
  ConnectionKeyPair local,
  IkResponder call,
});

/// Reads a [knock] with each of the device's [engrams].
///
/// Returns every match, in the order of [engrams] and then of the slots. A
/// knock may hold slots for several of them. The list is empty if none can
/// read it: a stranger's knock, one meant for another peer, one from this
/// device's own key, or random bytes. Every slot is tried with every engram
/// either way, so the time taken doesn't say which.
Future<List<KnockMatch>> readKnock(
  Uint8List knock,
  Iterable<LocalEngram> engrams,
) async {
  if (knock.length != knockLength) {
    throw ArgumentError.value(
      knock.length,
      'knock',
      'must be $knockLength bytes long',
    );
  }
  final found = <KnockMatch>[];
  for (final (:ensemble, :key) in engrams) {
    final prologue = prologueFor(ensemble);
    for (var at = 0; at < knockLength; at += knockSlotLength) {
      try {
        final call = await IkResponder.read(
          local: key,
          prologue: prologue,
          message: Uint8List.sublistView(knock, at, at + knockSlotLength),
        );
        found.add((ensemble: ensemble, local: key, call: call));
      } on NoiseException {
        continue;
      }
    }
  }
  return found;
}

final _random = Random.secure();

/// An unused slot, which must look like a real one. A real one starts with a
/// public key, whose last byte never has its top bit set, so this does too.
Future<Uint8List> _filler() async {
  final key = await ConnectionKeyPair.generate();
  return Uint8List.fromList([
    ...key.publicKey.bytes,
    for (var i = ConnectionKey.length; i < knockSlotLength; i++)
      _random.nextInt(256),
  ]);
}
