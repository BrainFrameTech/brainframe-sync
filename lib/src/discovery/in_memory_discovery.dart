// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:async';
import 'dart:io';

import 'peer_discovery.dart';

/// A pretend local network, for testing code that uses [PeerDiscovery].
final class InMemoryNetwork {
  final _running = <_InMemoryDiscovery>{};
  int _namesUsed = 0;

  /// Adds a device at [address]. It stays invisible until it is started.
  PeerDiscovery device(InternetAddress address) =>
      _InMemoryDiscovery(this, address);
}

final class _InMemoryDiscovery implements PeerDiscovery {
  _InMemoryDiscovery(this._network, this._address);

  final InMemoryNetwork _network;
  final InternetAddress _address;
  final _events = StreamController<DiscoveryEvent>.broadcast();
  Candidate? _self;

  @override
  Stream<DiscoveryEvent> get events => _events.stream;

  @override
  Future<void> start({required int port}) async {
    checkPort(port);
    if (_self != null) throw StateError('Discovery is already running');
    final self = _self = Candidate(
      name: (_network._namesUsed++).toRadixString(16).padLeft(32, '0'),
      address: _address,
      port: port,
    );
    for (final other in _network._running) {
      other._events.add(CandidateFound(self));
      _events.add(CandidateFound(other._self!));
    }
    _network._running.add(this);
  }

  @override
  Future<void> stop() async {
    final self = _self;
    if (self == null) return;
    _self = null;
    _network._running.remove(this);
    for (final other in _network._running) {
      other._events.add(CandidateLost(self));
      _events.add(CandidateLost(other._self!));
    }
  }
}
