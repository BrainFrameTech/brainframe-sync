// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:async';
import 'dart:io';

import 'byte_reader.dart';
import 'connection.dart';
import 'connection_key.dart';
import 'connection_policy.dart';
import 'doorkeeper.dart';
import 'ensemble_id.dart';
import 'handshake.dart';
import 'knock.dart';
import 'limits.dart';
import 'line.dart';
import 'tcp.dart';

/// The most connections one peer and ensemble may have open at once.
const _perPair = 2;

/// Opens a [Line] to [port] of [address], or returns null if it can't.
typedef Connect = Future<Line?> Function(InternetAddress address, int port);

/// Keeps this device's connections, in both directions and every ensemble
/// (docs/design/connection.md, decisions 6, 8 and 9).
///
/// - **One for each peer and ensemble.** Of two between the same two peers,
///   the peer with the lower key chooses which stays, and says so with
///   "ready". The other peer never closes one as a duplicate, so the two ends
///   can't each keep a different one.
/// - **At most [ConnectionLimits.places] places**, one for each peer and
///   ensemble, whose connections share it: at most two, one each way, while a
///   duplicate waits to be settled. When all are taken, the one quiet longest
///   gives up its place, if it has been idle; otherwise the new one is
///   refused.
/// - **Only members and the invited.** The app is asked again once a call is
///   proved, and whenever it says membership changed.
///
/// The app is handed each connection once it is ready.
final class ConnectionManager implements CallAnswerer {
  /// Keeps connections for this device's [engrams], letting in whom the
  /// [policy] allows, and hands each to `onConnection` once it is ready.
  ConnectionManager({
    required Iterable<LocalEngram> Function() engrams,
    required ConnectionPolicy policy,
    required this._onConnection,
    this.limits = const ConnectionLimits(),
    Connect? connect,
  }) : _engrams = engrams,
       _policy = policy,
       _connect =
           connect ??
           ((address, port) =>
               connectTcp(address, port, timeout: limits.handshakeTime)) {
    _doorkeeper = Doorkeeper(
      engrams: engrams,
      policy: policy,
      onAnswered: (call) =>
          unawaited(_register(call.peer, call.line, call.input)),
      limits: limits,
      connected: isConnected,
    );
  }

  /// The limits applied.
  final ConnectionLimits limits;

  final Iterable<LocalEngram> Function() _engrams;
  final ConnectionPolicy _policy;
  final void Function(Connection) _onConnection;
  final Connect _connect;
  late final Doorkeeper _doorkeeper;
  final _byPair = <(EnsembleId, ConnectionKey), List<Connection>>{};
  var _count = 0;
  var _stamp = 0;
  var _closed = false;

  /// How many connections are open, ready or not.
  int get count => _count;

  /// How many places are taken: peers and ensembles with a connection open.
  int get places => _byPair.length;

  /// The connections that are ready.
  Iterable<Connection> get ready => [
    for (final connections in _byPair.values)
      ...connections.where((c) => c.isReady),
  ];

  /// Whether this device has a connection to [remote] in [ensemble], ready or
  /// not.
  bool isConnected(EnsembleId ensemble, ConnectionKey remote) =>
      _byPair.containsKey((ensemble, remote));

  /// Takes a call that has just arrived on [line].
  @override
  void admit(Line line) => _doorkeeper.admit(line);

  /// Calls the [targets] at [port] of [address], leaving out any already
  /// connected.
  ///
  /// Returns whether the call was proved. A proved call may still be refused
  /// here, as a duplicate, or with every place taken.
  Future<bool> call({
    required InternetAddress address,
    required int port,
    required Iterable<KnockTarget> targets,
  }) async {
    final missing = [
      for (final target in targets)
        if (!isConnected(target.ensemble, target.remote)) target,
    ];
    if (_closed || missing.isEmpty) return false;
    final line = await _connect(address, port);
    if (line == null) return false;
    final placed = await callOver(
      line,
      targets: missing,
      timeout: limits.handshakeTime,
    );
    if (placed == null) return false;
    await _register(placed.peer, placed.line, placed.input);
    return true;
  }

  /// Asks the app again about every connection in [ensemble], and closes
  /// those to anyone who is now a stranger, such as a removed member.
  Future<void> membershipChanged(EnsembleId ensemble) async {
    final inEnsemble = [
      for (final MapEntry(:key, :value) in _byPair.entries)
        if (key.$1 == ensemble) ...value,
    ];
    for (final connection in inEnsemble) {
      final standing = await _policy.standingOf(ensemble, connection.remote);
      if (standing == Standing.stranger) {
        connection.close();
      } else {
        connection.standing = standing;
      }
    }
  }

  /// Stops answering, and closes every connection.
  @override
  void close() {
    _closed = true;
    _doorkeeper.close();
    for (final connection in [
      for (final connections in _byPair.values) ...connections,
    ]) {
      connection.close();
    }
  }

  Future<void> _register(ProvedPeer peer, Line line, ByteReader input) async {
    final Standing standing;
    try {
      // Asked again: the answer may have changed since the knock was read.
      standing = await _policy.standingOf(peer.ensemble, peer.remote);
    } catch (_) {
      line.destroy();
      rethrow;
    }
    // Nothing below waits, so no other call can slip in between the checks
    // and taking the place.
    if (_closed ||
        standing == Standing.stranger ||
        !_engrams().any(
          (engram) =>
              engram.ensemble == peer.ensemble &&
              engram.key.publicKey == peer.local.publicKey,
        )) {
      line.destroy();
      return;
    }
    final pair = (peer.ensemble, peer.remote);
    final chooses = peer.local.publicKey.compareTo(peer.remote) < 0;
    final existing = _byPair[pair];
    if (existing != null) {
      // The chooser keeps the one it has. The other end waits for the
      // chooser's word, in the place the pair already has. One each way is
      // all an honest peer needs.
      if (chooses || existing.length >= _perPair) {
        line.destroy();
        return;
      }
    } else if (places >= limits.places && !_makeRoom()) {
      line.destroy();
      return;
    }
    final connection = Connection(
      peer: peer,
      standing: standing,
      line: line,
      input: input,
      chooses: chooses,
      onReady: _ready,
      onClosed: _closedOne,
      stamp: () => _stamp++,
      limits: limits,
    );
    (_byPair[pair] ??= []).add(connection);
    _count++;
    if (connection.isReady) _onConnection(connection);
  }

  /// Frees the place of the idle connection quiet longest, and returns whether
  /// there was one.
  bool _makeRoom() {
    Connection? quietest;
    for (final connections in _byPair.values) {
      for (final connection in connections) {
        if (!connection.isReady || !connection.isIdle) continue;
        if (quietest == null || connection.lastSync < quietest.lastSync) {
          quietest = connection;
        }
      }
    }
    if (quietest == null) return false;
    for (final connection in [
      ...?_byPair[(quietest.ensemble, quietest.remote)],
    ]) {
      connection.close();
    }
    return true;
  }

  void _ready(Connection connection) {
    final others = _byPair[(connection.ensemble, connection.remote)]!;
    if (others.any((other) => other != connection && other.isReady)) {
      // The chooser said "ready" twice, which an honest one never does.
      connection.close();
      return;
    }
    _onConnection(connection);
  }

  void _closedOne(Connection connection) {
    final pair = (connection.ensemble, connection.remote);
    final connections = _byPair[pair]!;
    connections.remove(connection);
    if (connections.isEmpty) _byPair.remove(pair);
    _count--;
  }
}
