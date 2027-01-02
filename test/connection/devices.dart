// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:brainframe_sync/src/connection/connection.dart';
import 'package:brainframe_sync/src/connection/connection_key.dart';
import 'package:brainframe_sync/src/connection/connection_manager.dart';
import 'package:brainframe_sync/src/connection/connection_policy.dart';
import 'package:brainframe_sync/src/connection/ensemble_id.dart';
import 'package:brainframe_sync/src/connection/knock.dart';
import 'package:brainframe_sync/src/connection/known_address.dart';
import 'package:brainframe_sync/src/connection/limits.dart';
import 'package:brainframe_sync/src/discovery/peer_discovery.dart';

import 'line_pair.dart';

/// The app's answers, from [standings].
final class TestPolicy implements ConnectionPolicy {
  final standings = <(EnsembleId, ConnectionKey), Standing>{};

  /// Whether listing members fails.
  var listFails = false;

  /// How long listing each member takes.
  var listDelay = Duration.zero;

  /// Whether listing members never ends, nor gives any.
  var listStalls = false;

  /// How many times the members were listed.
  var listings = 0;

  /// How many questions about the standing of [key] were asked.
  int askedAbout(ConnectionKey key) => _askedFor[key] ?? 0;

  /// How many questions about standing were asked.
  int get questions => _askedFor.values.fold(0, (a, b) => a + b);

  /// Whether listing members gives them, then stalls, and never finishes
  /// cancelling either.
  var listHangs = false;

  @override
  Stream<ConnectionKey> membersOf(EnsembleId ensemble) {
    listings++;
    if (listHangs) {
      final hanging = StreamController<ConnectionKey>(
        onCancel: () => Completer<void>().future,
      );
      _members(ensemble).listen(hanging.add);
      return hanging.stream;
    }
    if (listDelay > Duration.zero) return _slowly(ensemble);
    if (!listStalls) return _members(ensemble);
    final stalled = StreamController<ConnectionKey>();
    _stalled.add(stalled);
    return stalled.stream;
  }

  final _stalled = <StreamController<ConnectionKey>>[];

  /// Ends every listing that stalled, and lists the members from now on.
  void endStalls() {
    listStalls = false;
    for (final stalled in _stalled) {
      unawaited(stalled.close());
    }
    _stalled.clear();
  }

  Stream<ConnectionKey> _slowly(EnsembleId ensemble) async* {
    await for (final key in _members(ensemble)) {
      await Future<void>.delayed(listDelay);
      yield key;
    }
  }

  Stream<ConnectionKey> _members(EnsembleId ensemble) => listFails
      ? Stream.error(StateError('The app failed.'))
      : Stream.fromIterable([
          for (final MapEntry(:key, :value) in standings.entries)
            if (key.$1 == ensemble && value == Standing.member) key.$2,
        ]);

  /// Each answer after the first [honest] for a key is "stranger", as if the
  /// app removed it in between.
  int? honest;

  /// Whether the answers after the first [honest] throw instead.
  var fails = false;
  var _asked = 0;

  /// Whether the second answer for each key never comes, as from an app that
  /// stalls once a call is proved.
  var stallsSecond = false;
  final _askedFor = <ConnectionKey, int>{};

  /// Whether the second answer for each key is held until [releaseHeld],
  /// though decided when asked, as from an app whose answer is out of date
  /// once it comes.
  var holdsSecond = false;
  final _held = <(Completer<Standing>, Standing)>[];

  /// Gives the answers held back.
  void releaseHeld() {
    for (final (waiting, standing) in _held) {
      waiting.complete(standing);
    }
    _held.clear();
  }

  /// Keys whose answers never come.
  final stalls = <ConnectionKey>{};

  /// Whether the second answer for each key is an error thrown at once, not
  /// a future that fails.
  var throwsSecond = false;

  @override
  Future<Standing> standingOf(EnsembleId ensemble, ConnectionKey key) {
    if (throwsSecond && (_askedFor[key] ?? 0) == 1) {
      _askedFor[key] = 2;
      throw StateError('The app failed at once.');
    }
    return _standingOf(ensemble, key);
  }

  Future<Standing> _standingOf(EnsembleId ensemble, ConnectionKey key) async {
    final asked = _askedFor[key] = (_askedFor[key] ?? 0) + 1;
    if (stalls.contains(key)) return Completer<Standing>().future;
    if (stallsSecond && asked == 2) return Completer<Standing>().future;
    if (holdsSecond && asked == 2) {
      final waiting = Completer<Standing>();
      _held.add((waiting, standings[(ensemble, key)] ?? Standing.stranger));
      return waiting.future;
    }
    final honest = this.honest;
    if (honest != null && ++_asked > honest) {
      if (fails) throw StateError('The app failed.');
      return Standing.stranger;
    }
    return standings[(ensemble, key)] ?? Standing.stranger;
  }
}

/// A device, with one key in each of its ensembles.
final class Device {
  Device(this.address, this.keys);

  final String address;
  final Map<EnsembleId, ConnectionKeyPair> keys;
  final policy = TestPolicy();
  final connections = <Connection>[];

  /// This device's end of each line it opened.
  final lines = <PairedLine>[];
  late final ConnectionManager manager;

  /// The name it announces, which changes when it restarts.
  var name = 'device ${_named++}';
  static var _named = 0;

  /// The port it announces.
  var port = 1;

  /// How long opening a line from this device takes.
  var dialTime = Duration.zero;

  /// Whether it takes calls: if not, a call to it can't open a line.
  var listening = true;

  /// Whether it takes calls but never says a word, so each call to it runs
  /// out of time.
  var silent = false;

  /// The errors from its app's policy that its manager reported.
  final appErrors = <Object>[];

  /// Told each time this device opens a line.
  void Function()? onDial;

  /// The addresses it tried to open a line to, in order.
  final dialled = <String>[];

  List<LocalEngram> get engrams {
    if (failEngrams case final error?) throw error;
    return [
      for (final MapEntry(:key, :value) in keys.entries)
        (ensemble: key, key: value),
    ];
  }

  /// What asking for [engrams] throws, if anything.
  Object? failEngrams;

  /// Starts its manager, which reaches the others in [network] by address and
  /// port.
  void start(
    Map<(String, int), Device> network, {
    ConnectionLimits limits = const ConnectionLimits(),
    Duration? latency,
    Random? random,
    bool hosted = false,
    Lookup? lookup,
  }) {
    manager = ConnectionManager(
      hosted: hosted,
      lookup: lookup,
      engrams: () => engrams,
      policy: policy,
      onConnection: connections.add,
      onAppError: (error, _) => appErrors.add(error),
      limits: limits,
      random: random ?? Random(1),
      connect: (address, port) async {
        final other = network[(address.address, port)];
        onDial?.call();
        dialled.add(address.address);
        if (dialTime > Duration.zero) await Future<void>.delayed(dialTime);
        if (other == null || !other.listening) {
          return null;
        }
        final (mine, theirs) = linePair(
          first: this.address,
          second: other.address,
          latency: latency,
        );
        if (!other.silent) other.manager.admit(theirs);
        lines.add(mine);
        return mine;
      },
    );
  }

  /// Lets [other] in, in every ensemble both are in.
  void welcome(Device other) {
    for (final MapEntry(:key, :value) in other.keys.entries) {
      if (keys.containsKey(key)) {
        policy.standings[(key, value.publicKey)] = Standing.member;
      }
    }
  }

  /// Discovery reports [other], under its name and port.
  void discover(Device other) => manager.discovered(
    CandidateFound(
      Candidate(
        name: other.name,
        address: InternetAddress(other.address),
        port: other.port,
      ),
    ),
  );

  /// Discovery reports [other] gone.
  void lose(Device other) => manager.discovered(
    CandidateLost(
      Candidate(
        name: other.name,
        address: InternetAddress(other.address),
        port: other.port,
      ),
    ),
  );

  /// Calls [other] for the [ensembles], or every one both are in.
  Future<CallOutcome> call(Device other, [Iterable<EnsembleId>? ensembles]) =>
      manager.call(
        address: InternetAddress(other.address),
        port: other.port,
        targets: [
          for (final ensemble in ensembles ?? keys.keys)
            if (other.keys[ensemble] case final theirs?)
              (
                ensemble: ensemble,
                local: keys[ensemble]!,
                remote: theirs.publicKey,
              ),
        ],
      );

  /// Its open connection to [other] in [ensemble], ready or not.
  Iterable<Connection> openTo(Device other, EnsembleId ensemble) =>
      connections.where(
        (c) =>
            !c.isClosed &&
            c.ensemble == ensemble &&
            c.remote == other.keys[ensemble]!.publicKey,
      );
}
