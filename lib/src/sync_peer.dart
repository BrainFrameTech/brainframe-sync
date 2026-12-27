// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:async';
import 'dart:io';

import 'connection/connection.dart';
import 'connection/connection_manager.dart';
import 'connection/connection_policy.dart';
import 'connection/ensemble_id.dart';
import 'connection/knock.dart';
import 'connection/limits.dart';
import 'connection/tcp.dart';
import 'discovery/peer_discovery.dart';

/// This device's part in sync: it listens for calls, finds other devices
/// through discovery and calls them, and keeps a connection to each member of
/// its engrams that it can reach.
///
/// It decides nothing about who is welcome: it asks the app's
/// [ConnectionPolicy] about every caller and every member it calls. It hands
/// each connection to the app once it is ready, and the app syncs over it.
final class SyncPeer {
  SyncPeer._(this._manager, this._listener, this._discovery);

  /// Starts listening on [port] of [address], then announces it through
  /// [discovery], and calls the devices it finds.
  ///
  /// [engrams] are this device's engrams, read again whenever they are
  /// needed, so the app can change them at any time. Each connection is
  /// handed to [onConnection] once it is ready. Errors from the [policy] end
  /// the call they came up in, and go to [onAppError]. Errors from
  /// [discovery], such as the user refusing access to the local network, go
  /// to [onDiscoveryError], and discovery keeps running.
  ///
  /// A [port] of 0 lets the system choose a free one, which [port] reports.
  /// [address] defaults to every IPv4 address of this device.
  static Future<SyncPeer> start({
    required Iterable<LocalEngram> Function() engrams,
    required ConnectionPolicy policy,
    required PeerDiscovery discovery,
    required void Function(Connection connection) onConnection,
    required void Function(Object error, StackTrace stack) onAppError,
    void Function(Object error)? onDiscoveryError,
    InternetAddress? address,
    int port = 0,
    ConnectionLimits limits = const ConnectionLimits(),
  }) async {
    final manager = ConnectionManager(
      engrams: engrams,
      policy: policy,
      onConnection: onConnection,
      onAppError: onAppError,
      limits: limits,
    );
    final CallListener listener;
    try {
      listener = await CallListener.bind(
        answerer: manager,
        address: address,
        port: port,
      );
    } catch (_) {
      // Such as the port being taken: the manager has timers to stop.
      manager.close();
      rethrow;
    }
    final peer = SyncPeer._(manager, listener, discovery);
    peer._events = discovery.events.listen(
      manager.discovered,
      onError: (Object error) => onDiscoveryError?.call(error),
    );
    try {
      await discovery.start(port: listener.port);
    } catch (_) {
      await peer._end(stopDiscovery: false);
      rethrow;
    }
    return peer;
  }

  final ConnectionManager _manager;
  final CallListener _listener;
  final PeerDiscovery _discovery;
  late final StreamSubscription<DiscoveryEvent> _events;
  var _closed = false;

  /// The port calls arrive on, and the one announced.
  int get port => _listener.port;

  /// How many connections are open, ready or not.
  int get connections => _manager.count;

  /// Says the app has something to send in [ensemble]: its members are called
  /// at once, rather than when their turn comes.
  void wantsToSend(EnsembleId ensemble) => _manager.wantsToSend(ensemble);

  /// Says membership of [ensemble] changed: every connection in it is checked
  /// again, and those to anyone now a stranger, such as a removed member, are
  /// closed. One the app doesn't confirm in time is closed too.
  Future<void> membershipChanged(EnsembleId ensemble) =>
      _manager.membershipChanged(ensemble);

  /// Says this device moved to another network, or woke from sleep, so what
  /// it learned about addresses no longer holds.
  void networkChanged() => _manager.networkChanged();

  /// Stops announcing, calling and answering, and closes every connection.
  Future<void> close() => _end(stopDiscovery: true);

  Future<void> _end({required bool stopDiscovery}) async {
    if (_closed) return;
    _closed = true;
    try {
      if (stopDiscovery) await _discovery.stop();
    } finally {
      await _events.cancel();
      // Closing the listener closes the manager, and with it every
      // connection.
      await _listener.close();
    }
  }
}
