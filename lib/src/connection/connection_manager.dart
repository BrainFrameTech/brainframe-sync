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
import 'known_address.dart';
import 'limits.dart';
import 'line.dart';
import 'tcp.dart';

/// The most connections one peer and ensemble may have open at once: one
/// call each way, while the peer with the lower key settles which stays. For
/// that, the other peer keeps at most one call of its own in progress to a
/// member, even at a device announced at several addresses.
const _perPair = 2;

/// Opens a [Line] to [port] of [address], or returns null if it can't.
typedef Connect = Future<Line?> Function(InternetAddress address, int port);

/// How one call ended.
enum CallOutcome {
  /// Nothing was left to call, or the manager has closed.
  nothingToCall,

  /// No line could be opened: nobody is listening there.
  unreachable,

  /// Too many calls already wait for a turn to start. Rounds try again once
  /// one does.
  busy,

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
/// The app is handed each connection once it is ready. Errors from the app's
/// policy end the call they came up in, and are handed back to the app.
final class ConnectionManager implements CallAnswerer {
  /// Keeps connections for this device's [engrams], letting in whom the
  /// [policy] allows, and hands each to `onConnection` once it is ready.
  /// Errors from the [policy] go to `onAppError`.
  ConnectionManager({
    required Iterable<LocalEngram> Function() engrams,
    required ConnectionPolicy policy,
    required this._onConnection,
    required this._onAppError,
    this.limits = const ConnectionLimits(),
    this._hosted = false,
    Connect? connect,
    Lookup? lookup,
    Random? random,
  }) : _engrams = engrams,
       _policy = policy,
       _lookup = lookup ?? InternetAddress.lookup,
       _random = random ?? Random(),
       _slots = Slots(
         limits.callsInProgress,
         mostWaiting: 2 * limits.addressesRemembered,
       ),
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
    // Once the wait is over, every device known at the address gets a round.
    _waits = WaitTable(
      limits,
      (address) => _callAgainAt(address, waited: true),
    );
    _refresh = Timer.periodic(limits.refreshInterval, (_) => _callAll());
    _doorkeeper = Doorkeeper(
      engrams: engrams,
      policy: policy,
      onAnswered: (call) =>
          unawaited(_register(call.peer, call.line, call.input)),
      limits: limits,
      connected: isConnected,
      onAppError: _onAppError,
    );
  }

  /// The limits applied.
  final ConnectionLimits limits;

  final Iterable<LocalEngram> Function() _engrams;
  final ConnectionPolicy _policy;
  final void Function(Connection) _onConnection;
  final void Function(Object error, StackTrace stack) _onAppError;
  // Cancellations of the app's member listings not yet done.
  final _cancelling = _Count();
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
  // Addresses the app gave, by host and port, and where each was found.
  final bool _hosted;
  final Lookup _lookup;
  final _known = <(String, int), _Known>{};
  final _knownAt = <(InternetAddress, int), _Known>{};
  final _lookupQueue = <_Known>{};
  var _lookups = 0;
  final _inRound = <(InternetAddress, int)>{};
  final _roundAgain = <(InternetAddress, int)>{};
  // Known devices whose rounds wait for others to end.
  final _skipped = <(InternetAddress, int)>{};
  // Members this device calls, where the other peer has the lower key and so
  // chooses, with a call of this device's own in progress, and rounds that
  // left them out for it, to run again once it ends.
  final _ownCalls = <Member, int>{};
  final _afterOwnCalls = <(InternetAddress, int)>{};
  // Counts changes of network: a knock that began before one is forgotten.
  var _network = 0;
  // Rounds paused until the knock budget for their address refills.
  final _paused = <(InternetAddress, int)>{};
  final _byPair = <(EnsembleId, ConnectionKey), List<Connection>>{};
  // Proved calls whose standing the app is being asked for, and how many of
  // its answers are awaited, those given up included.
  final _registering = <Line, EnsembleId>{};
  // Of those, the ones in an ensemble whose membership changed meanwhile.
  final _stale = <Line>{};
  var _asking = 0;
  var _count = 0;
  var _stamp = 0;
  var _closed = false;

  /// How many connections are open, ready or not.
  int get count => _count;

  /// How many places are taken: peers and ensembles with a connection open.
  int get places => _byPair.length;

  /// How many proved calls are waiting for the app to say whether they may
  /// stay.
  int get beingChecked => _registering.length;

  /// How many rounds are paused until the knock budget for their address
  /// refills.
  int get pausedRounds => _paused.length;

  /// How many rounds of calls are in progress, those still ending included.
  int get rounds => _inRound.length;

  /// How many calls wait for a turn to start.
  int get waitingToCall => _slots.waiting;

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
  /// Rounds use this too. Calling it directly skips their other limits. A
  /// change of network while it waits or calls gives it up.
  Future<CallOutcome> call({
    required InternetAddress address,
    required int port,
    required Iterable<KnockTarget> targets,
  }) async {
    final network = _network;
    return (await _knock(
      address,
      port,
      targets,
      () => !_closed && network == _network,
    )).outcome;
  }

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
    _paused.removeWhere((paused) => !_isTarget(paused));
    // Rounds for devices forgotten, lost or replaced stop waiting for a turn.
    _slots.sweep();
  }

  /// The app has something to send in [ensemble]: its members are called at
  /// once, even those held back, at every device known.
  void wantsToSend(EnsembleId ensemble) {
    if (_closed) return;
    _holds.release(ensemble);
    _callAll();
  }

  /// Calls [port] at [host], for every engram, until [removeKnownAddress],
  /// and says whether it will.
  ///
  /// [host] is an address, or a name looked up before each round, at most
  /// once in [ConnectionLimits.firstWait], and then called at the first
  /// [ConnectionLimits.addressesPerName] addresses it gives. A name that
  /// can't be looked up, or gives no address allowed, is looked up again
  /// after a wait that doubles from [ConnectionLimits.firstWait] to
  /// [ConnectionLimits.longestWait].
  ///
  /// It isn't kept, and false is returned, for an address
  /// [AddressSource.learned] that a hosted peer won't call, since it isn't
  /// public, or for one learned when every address kept was entered by a
  /// person: past [ConnectionLimits.knownAddresses], the oldest learned one
  /// gives way, and only a person's address may push out another person's.
  /// A host or port that can't be one is an [ArgumentError].
  bool addKnownAddress(String host, int port, {required AddressSource source}) {
    final (name, literal) = _hostOf(host);
    if (name.isEmpty || name.length > maxHostLength) {
      throw ArgumentError.value(host, 'host', 'Not a host name or address.');
    }
    if (port < 1 || port > 65535) {
      throw ArgumentError.value(port, 'port', 'Not a port.');
    }
    if (_closed || (literal != null && !_allowed(literal, source))) {
      return false;
    }
    final key = (name, port);
    var known = _known[key];
    if (known != null) {
      if (source == AddressSource.enteredByPerson) known.source = source;
    } else {
      if (_known.length >= limits.knownAddresses) {
        final learned = _known.values.where(
          (k) => k.source == AddressSource.learned,
        );
        if (learned.isEmpty && source == AddressSource.learned) return false;
        final oldest = learned.isEmpty ? _known.values.first : learned.first;
        _known.remove(oldest.key);
        _forget(oldest);
      }
      known = _known[key] = _Known(key, literal, source);
    }
    _lookUp(known);
    return true;
  }

  /// Stops calling [port] at [host], as given to [addKnownAddress]. Its
  /// connections stay.
  void removeKnownAddress(String host, int port) {
    final known = _known.remove((_hostOf(host).$1, port));
    if (known != null) _forget(known);
  }

  // [host] as it is kept: an address in one spelling, or a name in lower
  // case, with the address it is, if it is one.
  static (String, InternetAddress?) _hostOf(String host) {
    final trimmed = host.trim().toLowerCase();
    final parsed = InternetAddress.tryParse(trimmed);
    if (parsed == null) return (trimmed, null);
    final literal = InternetAddress.fromRawAddress(parsed.rawAddress);
    return (literal.address, literal);
  }

  /// This device moved to another network, or woke from sleep: what it
  /// learned about addresses no longer holds. The devices discovery found
  /// are called again at once, since it reports a device only when it first
  /// sees it, and one no longer there fails its round like any other.
  void networkChanged() {
    _network++;
    _misses.clear();
    _waits.clear();
    _budget.clear();
    _holds.clear();
    _paused.clear();
    _skipped.clear();
    _afterOwnCalls.clear();
    // The same names may give other addresses here.
    for (final known in _known.values) {
      known
        ..addresses = const []
        ..failures = 0
        ..fresh?.cancel()
        ..fresh = null;
    }
    _settleKnownAt();
    for (final known in [..._known.values]) {
      _lookUp(known);
    }
    if (!_closed) _callAll();
  }

  /// Asks the app again about every connection in [ensemble], and closes
  /// those to anyone who is now a stranger, such as a removed member.
  ///
  /// The connections are asked about [ConnectionLimits.appQuestions] at a
  /// time. One the app doesn't answer about within
  /// [ConnectionLimits.handshakeTime], or that waits as long for its turn to
  /// be asked about, is closed too: a removed member's connection never
  /// outlasts an app that stopped answering. Errors from the app close the
  /// connection and pass on.
  Future<void> membershipChanged(EnsembleId ensemble) async {
    for (final MapEntry(key: line, value: inEnsemble) in _registering.entries) {
      if (inEnsemble == ensemble) _stale.add(line);
    }
    final inEnsemble = [
      for (final MapEntry(:key, :value) in _byPair.entries)
        if (key.$1 == ensemble) ...value,
    ];
    await Future.wait([
      for (final connection in inEnsemble)
        () async {
          final Standing? standing;
          try {
            standing = await _askInTurn(ensemble, connection.remote);
          } catch (_) {
            connection.close();
            rethrow;
          }
          if (standing == null || standing == Standing.stranger) {
            connection.close();
          } else {
            connection.standing = standing;
          }
        }(),
    ]);
  }

  final _turnFreed = <Completer<void>>[];

  /// As [_ask], once fewer than [ConnectionLimits.appQuestions] answers are
  /// awaited; null if none is within [ConnectionLimits.handshakeTime].
  Future<Standing?> _askInTurn(EnsembleId ensemble, ConnectionKey key) async {
    var late = false;
    Completer<void>? freed;
    final giveUp = Timer(limits.handshakeTime, () {
      late = true;
      if (freed case final waiting? when !waiting.isCompleted) {
        waiting.complete();
      }
    });
    try {
      while (_asking >= limits.appQuestions) {
        if (_closed || late) return null;
        final waiting = freed = Completer<void>();
        _turnFreed.add(waiting);
        await waiting.future;
        _turnFreed.remove(waiting);
      }
      return await _ask(ensemble, key);
    } finally {
      giveUp.cancel();
    }
  }

  /// Asks the app for the standing of [key] in [ensemble], counting the
  /// question until the app answers, even once given up. Returns null if the
  /// app takes longer than [ConnectionLimits.handshakeTime], or if too many
  /// answers are awaited to ask.
  Future<Standing?> _ask(EnsembleId ensemble, ConnectionKey key) {
    if (_asking >= limits.appQuestions) return Future.value();
    _asking++;
    // Future.sync, so that an app that throws at once is counted out too.
    return Future.sync(() => _policy.standingOf(ensemble, key))
        .then<Standing?>((standing) => standing)
        .whenComplete(() {
          _asking--;
          for (final freed in [..._turnFreed]) {
            if (!freed.isCompleted) freed.complete();
          }
        })
        .timeout(limits.handshakeTime, onTimeout: () => null);
  }

  /// Stops answering and calling, and closes every connection.
  @override
  void close() {
    _closed = true;
    for (final known in _known.values) {
      known.deadline?.cancel();
    }
    _doorkeeper.close();
    _refresh.cancel();
    networkChanged();
    _devices.clear();
    _slots.releaseAll();
    for (final line in [..._registering.keys]) {
      line.destroy();
    }
    _registering.clear();
    _stale.clear();
    for (final connection in [
      for (final connections in _byPair.values) ...connections,
    ]) {
      connection.close();
    }
  }

  void _askForRound(InternetAddress address, int port, {bool waited = false}) {
    final key = (address, port);
    if (_closed || !_isTarget(key)) return;
    final known = _knownAt[key];
    if (known != null &&
        known.literal == null &&
        known.fresh == null &&
        !_devices.containsKey(key)) {
      // A name not looked up lately: looked up first, and called wherever
      // it is now.
      _lookUp(known);
      return;
    }
    if (_inRound.contains(key)) {
      _roundAgain.add(key);
    } else if (_inRound.length >= 2 * _targets) {
      // At most that many devices are known, so the rest are rounds for
      // devices since forgotten, still ending: those waiting for a turn stop
      // at once, the others once their call or the app's answer is done. This
      // one starts when one of them ends.
      _skipped
        ..removeWhere((skipped) => !_isTarget(skipped))
        ..add(key);
    } else if (_paused.contains(key) ||
        (!waited && !_waits.mayStart(address))) {
      _waits.ask(address);
    } else {
      unawaited(_round(address, port));
    }
  }

  void _callAgainAt(InternetAddress address, {bool waited = false}) {
    for (final (known, port) in {..._devices.keys, ..._knownAt.keys}) {
      if (known == address) _askForRound(known, port, waited: waited);
    }
  }

  // Every device discovery reports, and every known address, looked up again
  // if it is a name.
  void _callAll() {
    for (final (address, port) in [..._devices.keys]) {
      _askForRound(address, port);
    }
    for (final known in [..._known.values]) {
      _lookUp(known);
    }
  }

  // The most addresses there may be to call: devices discovery reports, and
  // where known addresses were found.
  int get _targets => limits.addressesRemembered + _knownAt.length;

  bool _isTarget((InternetAddress, int) key) =>
      _devices.containsKey(key) || _knownAt.containsKey(key);

  bool _allowed(InternetAddress address, AddressSource source) =>
      !_hosted ||
      source == AddressSource.enteredByPerson ||
      isPublicAddress(address);

  // Calls [known] where it was last found, after looking it up again if it
  // is a name not looked up in the last [ConnectionLimits.firstWait].
  void _lookUp(_Known known) {
    if (_closed || known.removed) return;
    if (known.literal case final literal?) {
      known.addresses = _choose(known, [literal]);
      _settleKnownAt();
      _callAt(known);
      return;
    }
    // Its rounds start once the lookup in progress ends.
    if (known.looking) return;
    if (known.fresh != null) {
      _callAt(known);
      return;
    }
    if (_lookups >= limits.lookupsInProgress) {
      _lookupQueue.add(known);
      return;
    }
    _lookups++;
    known.looking = true;
    final network = _network;
    final done = Completer<List<InternetAddress>>();
    void finish(List<InternetAddress> found) {
      if (!done.isCompleted) done.complete(found);
    }

    known.deadline = Timer(limits.lookupTime, () => finish(const []));
    unawaited(
      Future.sync(
        () => _lookup(known.key.$1),
      ).then(finish, onError: (Object _) => finish(const [])).whenComplete(() {
        // Only now: one past its deadline still holds a thread.
        _lookups--;
        _nextLookup();
      }),
    );
    unawaited(
      done.future.then((found) {
        known
          ..looking = false
          ..deadline?.cancel()
          ..deadline = null;
        if (_closed || known.removed) return;
        if (network != _network) {
          _lookUp(known);
          return;
        }
        final chosen = _choose(known, found);
        final Duration wait;
        if (chosen.isEmpty) {
          wait = _backoff(known.failures++);
        } else {
          known.failures = 0;
          wait = limits.firstWait;
        }
        known
          ..addresses = chosen
          ..fresh = Timer(wait, () {
            known.fresh = null;
            // Nowhere to call it: try the name again.
            if (known.addresses.isEmpty) _lookUp(known);
          });
        _settleKnownAt();
        _callAt(known);
      }),
    );
  }

  Duration _backoff(int failures) {
    var wait = limits.firstWait;
    for (var i = 0; i < failures && wait < limits.longestWait; i++) {
      wait *= 2;
    }
    return wait < limits.longestWait ? wait : limits.longestWait;
  }

  void _nextLookup() {
    while (_lookups < limits.lookupsInProgress && _lookupQueue.isNotEmpty) {
      final next = _lookupQueue.first;
      _lookupQueue.remove(next);
      _lookUp(next);
    }
  }

  // The addresses [found] for [known] that may be called, at most
  // [ConnectionLimits.addressesPerName]: IPv4 and IPv6 in turn, so that a
  // device listening on only one is still tried.
  List<InternetAddress> _choose(_Known known, List<InternetAddress> found) {
    final allowed = <InternetAddress>[];
    for (final address in found) {
      if (_allowed(address, known.source) && !allowed.contains(address)) {
        allowed.add(address);
      }
    }
    if (allowed.isEmpty) return const [];
    final first = allowed.first.type;
    final queues = [
      [...allowed.where((a) => a.type == first)],
      [...allowed.where((a) => a.type != first)],
    ];
    final chosen = <InternetAddress>[];
    for (var i = 0; chosen.length < limits.addressesPerName; i++) {
      if (i >= queues[0].length && i >= queues[1].length) break;
      for (final queue in queues) {
        if (i < queue.length && chosen.length < limits.addressesPerName) {
          chosen.add(queue[i]);
        }
      }
    }
    return chosen;
  }

  void _callAt(_Known known) {
    for (final address in known.addresses) {
      _askForRound(address, known.key.$2);
    }
  }

  void _forget(_Known known) {
    known
      ..removed = true
      ..addresses = const [];
    known.fresh?.cancel();
    known.deadline?.cancel();
    _lookupQueue.remove(known);
    _settleKnownAt();
  }

  // Where each known address was found, from what each last gave; the rounds
  // to anywhere no longer in it stop.
  void _settleKnownAt() {
    _knownAt.clear();
    for (final known in _known.values) {
      for (final address in known.addresses) {
        _knownAt.putIfAbsent((address, known.key.$2), () => known);
      }
    }
    _paused.removeWhere((paused) => !_isTarget(paused));
    _slots
      ..mostWaiting = 2 * _targets
      ..sweep();
  }

  Duration _retryDelay() =>
      limits.idleTime +
      Duration(
        microseconds: _random.nextInt(limits.retryJitter.inMicroseconds + 1),
      );

  /// One round to [port] of [address]: knocks, one at a time, until every
  /// member not yet connected, missed or held back has been tried.
  ///
  /// It stops as soon as it no longer holds: when the manager closes, the
  /// network changes, or the device there is lost, forgotten or replaced.
  Future<void> _round(InternetAddress address, int port) async {
    final key = (address, port);
    final network = _network;
    final name = _devices[key];
    final wasKnown = _knownAt.containsKey(key);
    bool holds() =>
        !_closed &&
        network == _network &&
        ((name != null && _devices[key] == name) ||
            (wasKnown && _knownAt.containsKey(key)));
    // Asked before the address counts as in a round: if the app fails, the
    // round never starts, rather than leave the address in one for good.
    final List<LocalEngram> engrams;
    try {
      // Read now, whole, so a list that fails as it is read fails here.
      engrams = _engrams().toList();
    } on Object catch (error, stack) {
      _onAppError(error, stack);
      return;
    }
    _inRound.add(key);
    _waits.started(address);
    var knocked = false;
    var answered = false;
    var reached = true;
    var busy = false;
    // Whether members were left out for a call of this device's own already
    // in progress to them, at another address.
    var deferred = false;
    final members = _MemberCursor(
      engrams,
      _policy,
      limits.handshakeTime,
      _cancelling,
      limits.appQuestions,
    );
    final carried = <KnockTarget>[];
    try {
      while (holds()) {
        if (_budget.isSpent(address)) {
          // Paused, not failed: the rest wait until the budget refills.
          _paused.add(key);
          break;
        }
        final batch = <KnockTarget>[];
        bool wanted(KnockTarget t) {
          if (isConnected(t.ensemble, t.remote) ||
              _misses.contains(address, port, (t.ensemble, t.remote)) ||
              _holds.contains((t.ensemble, t.remote)) ||
              batch.any(
                (b) => b.ensemble == t.ensemble && b.remote == t.remote,
              )) {
            return false;
          }
          // Where the other peer chooses, one call of our own at a time, so
          // that ours never fill the places the pair has before its call
          // arrives. The lower key may call at every address: it closes the
          // extra connections itself.
          if (!_chooses(t) && _ownCalls.containsKey((t.ensemble, t.remote))) {
            deferred = true;
            return false;
          }
          return true;
        }

        for (final target in carried) {
          if (wanted(target)) batch.add(target);
        }
        carried.clear();
        while (batch.length < knockSlots) {
          final next = await members.next();
          if (next == null || !holds()) break;
          if (wanted(next)) batch.add(next);
        }
        if (batch.isEmpty || !holds()) break;
        if (places >= limits.places && !_hasIdlePlace()) {
          // Every place is busy: try again once one may have gone idle.
          for (final t in batch) {
            _holds.add((t.ensemble, t.remote), address, _retryDelay());
          }
          continue;
        }
        // Checked again with no wait before the knock is counted, since
        // another round may have started a call to one of them while this one
        // read the members.
        final before = batch.length;
        batch.removeWhere(
          (t) => !_chooses(t) && _ownCalls.containsKey((t.ensemble, t.remote)),
        );
        if (batch.length < before) deferred = true;
        if (batch.isEmpty) continue;
        knocked = true;
        final own = [
          for (final t in batch)
            if (!_chooses(t)) (t.ensemble, t.remote),
        ];
        for (final member in own) {
          _ownCalls[member] = (_ownCalls[member] ?? 0) + 1;
        }
        final ({CallOutcome outcome, ProvedPeer? peer}) result;
        try {
          result = await _knock(address, port, batch, holds);
        } finally {
          _endOwnCalls(own);
        }
        if (!holds()) break;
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
          case CallOutcome.busy:
            // Too many calls wait for a turn: this round waits for one of
            // them to start, and nothing is learned.
            busy = true;
            _skipped.add(key);
          case CallOutcome.nothingToCall:
            break;
        }
        if (!reached || busy) break;
      }
    } finally {
      members.cancel();
      _inRound.remove(key);
      if (deferred && holds()) {
        _afterOwnCalls
          ..removeWhere((waiting) => !_isTarget(waiting))
          ..add(key);
      }
      if (!holds()) {
        // Whatever this round learned no longer holds.
      } else if (answered) {
        _waits.reset(address);
      } else if (knocked && !_paused.contains(key) && !_connectedTo(address)) {
        // Only knocks for members not there, while one at that address is
        // connected, aren't a failure: the device is there, and answering.
        _waits.failed(address);
      }
      if (_roundAgain.remove(key) && !busy) _askForRound(address, port);
      if (!busy) _startSkipped();
    }
  }

  bool _chooses(KnockTarget target) =>
      target.local.publicKey.compareTo(target.remote) < 0;

  // Ends this device's own calls to [members]; rounds that left them out for
  // those calls run again once none is left.
  void _endOwnCalls(List<Member> members) {
    for (final member in members) {
      final left = _ownCalls[member]! - 1;
      if (left == 0) {
        _ownCalls.remove(member);
      } else {
        _ownCalls[member] = left;
      }
    }
    if (members.isEmpty || _afterOwnCalls.isEmpty) return;
    final waiting = [..._afterOwnCalls];
    _afterOwnCalls.clear();
    for (final (address, port) in waiting) {
      // Not a new round but the rest of one, so the gap between rounds
      // doesn't apply.
      _askForRound(address, port, waited: true);
    }
  }

  /// Starts the round of the first device still known that waits for one.
  void _startSkipped() {
    for (final key in [..._skipped]) {
      _skipped.remove(key);
      if (!_isTarget(key)) continue;
      _askForRound(key.$1, key.$2);
      return;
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
    bool Function() holds,
  ) async {
    const nothing = (outcome: CallOutcome.nothingToCall, peer: null);
    final missing = [
      for (final target in targets)
        if (!isConnected(target.ensemble, target.remote)) target,
    ];
    if (missing.isEmpty || !holds()) return nothing;
    if (!_slots.mayWait) return (outcome: CallOutcome.busy, peer: null);
    if (!await _slots.take(holds)) return nothing;
    try {
      // Each wait is a chance for the call to stop holding: then whatever it
      // opened is closed, and it learns nothing.
      if (!holds()) return nothing;
      // Made before the line opens: the other side gives a caller 3 seconds
      // for its knock, and making one takes a slow device a while.
      final knock = await Knock.start(missing);
      if (!holds()) return nothing;
      final line = await _connect(address, port);
      if (!holds()) {
        line?.destroy();
        return nothing;
      }
      if (line == null) return (outcome: CallOutcome.unreachable, peer: null);
      final placed = await callOver(
        line,
        targets: missing,
        timeout: limits.handshakeTime,
        knock: knock,
      );
      if (!holds()) {
        line.destroy();
        return nothing;
      }
      if (placed == null) return (outcome: CallOutcome.unanswered, peer: null);
      final peer = placed.peer;
      if (await _register(peer, placed.line, placed.input, holds) ==
              _Registered.full &&
          holds()) {
        _holds.add((peer.ensemble, peer.remote), address, _retryDelay());
      }
      return (outcome: CallOutcome.answered, peer: peer);
    } finally {
      _slots.give();
      _startSkipped();
    }
  }

  /// Asks the app again about a proved call, and takes it if it may stay.
  ///
  /// While the app answers, the line holds no place, so it is bounded on its
  /// own: the app has [ConnectionLimits.handshakeTime] to answer, and at most
  /// [ConnectionLimits.appQuestions] answers may be awaited, those given up
  /// included.
  Future<_Registered> _register(
    ProvedPeer peer,
    Line line,
    ByteReader input, [
    bool Function()? holds,
  ]) async {
    if (_closed || _asking >= limits.appQuestions) {
      line.destroy();
      return _Registered.refused;
    }
    _registering[line] = peer.ensemble;
    final Standing standing;
    try {
      // Asked again: the answer may have changed since the knock was read.
      standing = await _ask(peer.ensemble, peer.remote) ?? Standing.stranger;
    } catch (error, stack) {
      _registering.remove(line);
      _stale.remove(line);
      line.destroy();
      _onAppError(error, stack);
      return _Registered.refused;
    }
    // Nothing below waits, so no other call can slip in between the checks
    // and taking the place.
    // Refused if closed meanwhile, if the call no longer holds, or if the
    // app said membership changed while it answered, since the answer may
    // be from before.
    final stale = _stale.remove(line);
    bool stillHeld() {
      try {
        return _engrams().any(
          (engram) =>
              engram.ensemble == peer.ensemble &&
              engram.key.publicKey == peer.local.publicKey,
        );
      } on Object catch (error, stack) {
        _onAppError(error, stack);
        return false;
      }
    }

    if (_registering.remove(line) == null ||
        stale ||
        !(holds?.call() ?? true) ||
        _closed ||
        standing == Standing.stranger ||
        !stillHeld()) {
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
    final others = [
      ...?_byPair[(connection.ensemble, connection.remote)],
    ].where((other) => other != connection && other.isReady).toList();
    if (others.isNotEmpty) {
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
  _MemberCursor(
    Iterable<LocalEngram> engrams,
    this._policy,
    this._patience,
    this._cancelling,
    this._mostCancelling,
  ) : _engrams = engrams.iterator;

  final Iterator<LocalEngram> _engrams;
  final ConnectionPolicy _policy;

  // How long the app may take to give the next member, before the listing
  // counts as ended.
  final Duration _patience;

  // Cancellations not yet done, for all cursors. While there are too many,
  // no more listings start, since the app's work can't be stopped.
  final _Count _cancelling;
  final int _mostCancelling;

  LocalEngram? _engram;
  // The current listing, while it may still give members.
  StreamIterator<ConnectionKey>? _members;

  /// The next member, or null once there are no more, or once the app fails
  /// to list them or takes too long.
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
      if (!_engrams.moveNext() || _cancelling.value >= _mostCancelling) {
        _engram = null;
        return null;
      }
      _engram = _engrams.current;
      _members = StreamIterator(_policy.membersOf(_engrams.current.ensemble));
    }
  }

  // The next member of the listing, if any. A listing that ends by itself
  // needs no cancelling; one that fails or stalls is cancelled.
  Future<bool> _moveNext(StreamIterator<ConnectionKey> members) async {
    var more = false;
    var ended = true;
    try {
      more = await members.moveNext().timeout(
        _patience,
        onTimeout: () {
          ended = false;
          return false;
        },
      );
    } on Object {
      ended = false;
    }
    if (!more) {
      _members = null;
      if (!ended) _cancel(members);
    }
    return more;
  }

  // Cancels a listing without waiting for the app, counting it until done.
  void _cancel(StreamIterator<ConnectionKey> members) {
    _cancelling.value++;
    unawaited(
      Future.sync(
        members.cancel,
      ).catchError((Object _) {}).whenComplete(() => _cancelling.value--),
    );
  }

  /// Stops reading, without waiting for the app.
  void cancel() {
    final members = _members;
    _members = null;
    _engram = null;
    if (members != null) _cancel(members);
  }
}

final class _Count {
  var value = 0;
}

// An address the app gave to call.
final class _Known {
  _Known(this.key, this.literal, this.source);

  // The host, as a name in lower case or an address, and the port.
  final (String, int) key;

  // The host, if it is an address, so never looked up.
  final InternetAddress? literal;
  AddressSource source;

  // Where it was last found.
  List<InternetAddress> addresses = const [];
  bool looking = false;
  bool removed = false;

  // Lookups in a row that gave nowhere to call it.
  int failures = 0;

  // Running while the last lookup is recent enough to use, or until the next
  // try after one that failed.
  Timer? fresh;

  // When the lookup in progress runs out of time.
  Timer? deadline;
}
