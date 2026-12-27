// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:io';
import 'dart:math';

import 'package:brainframe_sync/src/connection/connection.dart';
import 'package:brainframe_sync/src/connection/connection_key.dart';
import 'package:brainframe_sync/src/connection/connection_manager.dart';
import 'package:brainframe_sync/src/connection/connection_policy.dart';
import 'package:brainframe_sync/src/connection/ensemble_id.dart';
import 'package:brainframe_sync/src/connection/knock.dart';
import 'package:brainframe_sync/src/connection/limits.dart';
import 'package:brainframe_sync/src/discovery/peer_discovery.dart';

import 'line_pair.dart';

/// The app's answers, from [standings].
final class TestPolicy implements ConnectionPolicy {
  final standings = <(EnsembleId, ConnectionKey), Standing>{};

  /// Whether listing members fails.
  var listFails = false;

  @override
  Stream<ConnectionKey> membersOf(EnsembleId ensemble) => listFails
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

  @override
  Future<Standing> standingOf(EnsembleId ensemble, ConnectionKey key) async {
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
  var name = 'device';

  /// The port it announces.
  var port = 1;

  /// Whether it takes calls: if not, a call to it can't open a line.
  var listening = true;

  /// Told each time this device opens a line.
  void Function()? onDial;

  /// The addresses it tried to open a line to, in order.
  final dialled = <String>[];

  List<LocalEngram> get engrams => [
    for (final MapEntry(:key, :value) in keys.entries)
      (ensemble: key, key: value),
  ];

  /// Starts its manager, which reaches the others in [network] by address and
  /// port.
  void start(
    Map<(String, int), Device> network, {
    ConnectionLimits limits = const ConnectionLimits(),
    Duration? latency,
    Random? random,
  }) {
    manager = ConnectionManager(
      engrams: () => engrams,
      policy: policy,
      onConnection: connections.add,
      limits: limits,
      random: random ?? Random(1),
      connect: (address, port) async {
        final other = network[(address.address, port)];
        onDial?.call();
        dialled.add(address.address);
        if (other == null || !other.listening) {
          return null;
        }
        final (mine, theirs) = linePair(
          first: this.address,
          second: other.address,
          latency: latency,
        );
        other.manager.admit(theirs);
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
