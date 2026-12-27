// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:async';
import 'dart:io';
import 'dart:math';

import '../discovery/peer_discovery.dart';
import 'byte_reader.dart';
import 'calling.dart';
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

/// How one call ended.
enum CallOutcome {
  /// Nothing was left to call, or the manager has closed.
  nothingToCall,

  /// No line could be opened: nobody is listening there.
  unreachable,

  /// Nobody there answered for any of the members called.
  unanswered,

  /// A member there answered and proved itself. The connection may still be
  /// refused here, as a duplicate or with every place taken.
  answered,
}

/// What became of a proved call.
enum _Registered { took, duplicate, full, refused }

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
/// - **Calls out in rounds.** Each device that discovery reports gets a round
///   of calls for the members not yet connected, 8 to a knock, with the limits
///   of "Calling out, in rounds": misses remembered, waits after rounds that
///   connected nothing, a budget of failed knocks, and at most
///   [ConnectionLimits.callsInProgress] calls at once.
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
    Random? random,
  }) : _engrams = engrams,
       _policy = policy,
       _random = random ?? Random(),
       _slots = Slots(limits.callsInProgress),
       _connect =
           connect ??
           ((address, port) =>
               connectTcp(address, port, timeout: limits.handshakeTime)) {
    _holds = HoldTable(limits, _callAgainAt);
    _misses = MissTable(limits, _askForRound);
    _budget = KnockBudget(limits, (address) {
      for (final (known, port) in [..._paused]) {
        if (known != address) continue;
        _paused.remove((known, port));
        _askForRound(known, port);
      }
    });
    _waits = WaitTable(limits, (address, ports) {
      for (final port in ports) {
        _askForRound(address, port);
      }
    });
    _refresh = Timer.periodic(limits.refreshInterval, (_) {
      for (final (address, port) in [..._devices.keys]) {
        _askForRound(address, port);
      }
    });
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
  final Random _random;
  final Slots _slots;
  late final MissTable _misses;
  late final KnockBudget _budget;
  late final HoldTable _holds;
  late final WaitTable _waits;
  late final Timer _refresh;
  late final Doorkeeper _doorkeeper;
  // Devices discovery reports, by address and port, with the name announced.
  final _devices = <(InternetAddress, int), String>{};
  final _inRound = <(InternetAddress, int)>{};
  final _roundAgain = <(InternetAddress, int)>{};
  // Counts changes of network: a knock that began before one is forgotten.
  var _network = 0;
  // Rounds paused until the knock budget for their address refills.
  final _paused = <(InternetAddress, int)>{};
  final _byPair = <(EnsembleId, ConnectionKey), List<Connection>>{};
  var _count = 0;
  var _stamp = 0;
  var _closed = false;

  /// How many connections are open, ready or not.
  int get count => _count;

  /// How many places are taken: peers and ensembles with a connection open.
  int get places => _byPair.length;

  /// How many calls this device is making now.
  int get calling => _slots.taken(limits.callsInProgress);

  /// How many members are remembered as not at an address.
  int get misses => _misses.length;

  /// How many members are held back from calling for a while.
  int get heldBack => _holds.length;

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

  /// Calls the [targets] at [port] of [address] once, leaving out any already
  /// connected, within the limit of calls in progress.
  ///
  /// Rounds use this too. Calling it directly skips their other limits.
  Future<CallOutcome> call({
    required InternetAddress address,
    required int port,
    required Iterable<KnockTarget> targets,
  }) async => (await _knock(address, port, targets)).outcome;

  /// Takes what discovery reports: a device found starts a round, and one
  /// announced under a new name at the same address and port is a different
  /// device, whose misses and wait are forgotten.
  ///
  /// A device lost is no longer called, but its connections stay, since
  /// goodbyes can be forged.
  void discovered(DiscoveryEvent event) {
    if (_closed) return;
    final Candidate(:address, :port, :name) = event.candidate;
    final key = (address, port);
    switch (event) {
      case CandidateFound():
        final known = _devices.remove(key);
        if (known != null && known != name) {
          _misses.forgetAt(address, port);
          _waits.reset(address);
        }
        if (known == null && _devices.length >= limits.addressesRemembered) {
          _devices.remove(_devices.keys.first);
        }
        _devices[key] = name;
        _askForRound(address, port);
      case CandidateLost():
        if (_devices[key] == name) _devices.remove(key);
    }
  }

  /// The app has something to send in [ensemble]: its members are called at
  /// once, even those held back, at every device known.
  void wantsToSend(EnsembleId ensemble) {
    if (_closed) return;
    _holds.release(ensemble);
    for (final (address, port) in [..._devices.keys]) {
      _askForRound(address, port);
    }
  }

  /// This device moved to another network, or woke from sleep: what it knew
  /// about addresses no longer holds. Discovery reports the devices again.
  void networkChanged() {
    _network++;
    _misses.clear();
    _waits.clear();
    _budget.clear();
    _holds.clear();
    _devices.clear();
    _paused.clear();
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

  /// Stops answering and calling, and closes every connection.
  @override
  void close() {
    _closed = true;
    _doorkeeper.close();
    _refresh.cancel();
    networkChanged();
    _slots.releaseAll();
    for (final connection in [
      for (final connections in _byPair.values) ...connections,
    ]) {
      connection.close();
    }
  }

  void _askForRound(InternetAddress address, int port) {
    if (_closed || !_devices.containsKey((address, port))) return;
    final key = (address, port);
    if (_inRound.contains(key)) {
      _roundAgain.add(key);
    } else if (_paused.contains(key) || !_waits.mayStart(address)) {
      _waits.ask(address, port);
    } else {
      unawaited(_round(address, port));
    }
  }

  void _callAgainAt(InternetAddress address) {
    for (final (known, port) in [..._devices.keys]) {
      if (known == address) _askForRound(known, port);
    }
  }

  Duration _retryDelay() =>
      limits.idleTime +
      Duration(
        microseconds: _random.nextInt(limits.retryJitter.inMicroseconds + 1),
      );

  /// One round to [port] of [address]: knocks, one at a time, until every
  /// member not yet connected, missed or held back has been tried.
  Future<void> _round(InternetAddress address, int port) async {
    final key = (address, port);
    final network = _network;
    _inRound.add(key);
    _waits.started(address);
    var knocked = false;
    var answered = false;
    var reached = true;
    final members = _MemberCursor(_engrams(), _policy);
    final carried = <KnockTarget>[];
    try {
      while (!_closed && network == _network) {
        if (_budget.isSpent(address)) {
          // Paused, not failed: the rest wait until the budget refills.
          _paused.add(key);
          break;
        }
        final batch = <KnockTarget>[];
        bool wanted(KnockTarget t) =>
            !isConnected(t.ensemble, t.remote) &&
            !_misses.contains(address, port, (t.ensemble, t.remote)) &&
            !_holds.contains((t.ensemble, t.remote)) &&
            !batch.any((b) => b.ensemble == t.ensemble && b.remote == t.remote);
        for (final target in carried) {
          if (wanted(target)) batch.add(target);
        }
        carried.clear();
        while (batch.length < knockSlots) {
          final next = await members.next();
          if (next == null) break;
          if (wanted(next)) batch.add(next);
        }
        if (batch.isEmpty) break;
        if (places >= limits.places && !_hasIdlePlace()) {
          // Every place is busy: try again once one may have gone idle.
          for (final t in batch) {
            _holds.add((t.ensemble, t.remote), address, _retryDelay());
          }
          continue;
        }
        knocked = true;
        final result = await _knock(address, port, batch);
        if (_closed || network != _network) break;
        switch (result.outcome) {
          case CallOutcome.unreachable:
            reached = false;
          case CallOutcome.unanswered:
            for (final t in batch) {
              if (!isConnected(t.ensemble, t.remote)) {
                _misses.add(address, port, (t.ensemble, t.remote));
              }
            }
            _budget.add(address);
          case CallOutcome.answered:
            answered = true;
            final peer = result.peer!;
            carried.addAll(
              batch.where(
                (t) => t.ensemble != peer.ensemble || t.remote != peer.remote,
              ),
            );
          case CallOutcome.nothingToCall:
            break;
        }
        if (!reached) break;
      }
    } finally {
      await members.cancel();
      _inRound.remove(key);
      final current = !_closed && network == _network;
      if (!current) {
        // Whatever this round learned no longer holds.
      } else if (answered) {
        _waits.reset(address);
      } else if (knocked && !_paused.contains(key) && !_connectedTo(address)) {
        // Only knocks for members not there, while one at that address is
        // connected, aren't a failure: the device is there, and answering.
        _waits.failed(address);
      }
      if (_roundAgain.remove(key)) _askForRound(address, port);
    }
  }

  bool _connectedTo(InternetAddress address) => _byPair.values.any(
    (connections) => connections.any((c) => c.address == address),
  );

  bool _hasIdlePlace() => _byPair.values.any(
    (connections) => connections.any((c) => c.isReady && c.isIdle),
  );

  Future<({CallOutcome outcome, ProvedPeer? peer})> _knock(
    InternetAddress address,
    int port,
    Iterable<KnockTarget> targets,
  ) async {
    final missing = [
      for (final target in targets)
        if (!isConnected(target.ensemble, target.remote)) target,
    ];
    if (_closed || missing.isEmpty) {
      return (outcome: CallOutcome.nothingToCall, peer: null);
    }
    await _slots.take();
    try {
      if (_closed) return (outcome: CallOutcome.nothingToCall, peer: null);
      final line = await _connect(address, port);
      if (line == null) return (outcome: CallOutcome.unreachable, peer: null);
      final placed = await callOver(
        line,
        targets: missing,
        timeout: limits.handshakeTime,
      );
      if (placed == null) return (outcome: CallOutcome.unanswered, peer: null);
      final peer = placed.peer;
      final network = _network;
      if (await _register(peer, placed.line, placed.input) ==
              _Registered.full &&
          network == _network) {
        _holds.add((peer.ensemble, peer.remote), address, _retryDelay());
      }
      return (outcome: CallOutcome.answered, peer: peer);
    } finally {
      _slots.give();
    }
  }

  Future<_Registered> _register(
    ProvedPeer peer,
    Line line,
    ByteReader input,
  ) async {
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
      return _Registered.refused;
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
        return _Registered.duplicate;
      }
    } else if (places >= limits.places && !_makeRoom()) {
      line.destroy();
      return _Registered.full;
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
    return _Registered.took;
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
      connection.giveUpPlace();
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
    // Lost, not closed on purpose, and now with no connection at all: call
    // again once its place may have come round.
    if (!_closed && connection.wasLost && connections.isEmpty) {
      _holds.add(pair, connection.address, _retryDelay());
    }
  }
}

/// Every member of every engram here, but this device's own keys, read from
/// the app a few at a time.
final class _MemberCursor {
  _MemberCursor(Iterable<LocalEngram> engrams, this._policy)
    : _engrams = engrams.iterator;

  final Iterator<LocalEngram> _engrams;
  final ConnectionPolicy _policy;
  LocalEngram? _engram;
  StreamIterator<ConnectionKey>? _members;

  /// The next member, or null once there are no more, or once the app fails
  /// to list them.
  Future<KnockTarget?> next() async {
    while (true) {
      final members = _members;
      final engram = _engram;
      if (members != null && engram != null) {
        while (await _moveNext(members)) {
          final remote = members.current;
          if (remote == engram.key.publicKey) continue;
          return (ensemble: engram.ensemble, local: engram.key, remote: remote);
        }
      }
      if (!_engrams.moveNext()) {
        _engram = null;
        _members = null;
        return null;
      }
      _engram = _engrams.current;
      _members = StreamIterator(_policy.membersOf(_engrams.current.ensemble));
    }
  }

  static Future<bool> _moveNext(StreamIterator<ConnectionKey> members) async {
    try {
      return await members.moveNext();
    } on Object {
      return false;
    }
  }

  /// Stops reading.
  Future<void> cancel() async => _members?.cancel();
}
