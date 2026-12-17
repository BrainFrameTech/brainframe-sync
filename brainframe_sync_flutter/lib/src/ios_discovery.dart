// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:async';
import 'dart:io';

import 'package:brainframe_sync/brainframe_sync.dart';
import 'package:flutter/services.dart';

import 'channels.dart';

/// [PeerDiscovery] on iOS, through the system's Bonjour service.
///
/// iOS only lets an app send its own mDNS packets with a special entitlement
/// that Apple has to approve, so this asks Bonjour to announce and browse
/// instead. The announcement is the same as on other platforms: a random name,
/// the port and the format version.
///
/// The app must list `_brainframe._tcp` under `NSBonjourServices` and explain
/// its use under `NSLocalNetworkUsageDescription` in its `Info.plist`. iOS asks
/// the user the first time discovery runs. If the user refuses, [events]
/// carries a [LocalNetworkAccessDenied] error.
///
/// Bonjour reports the addresses a peer announces, not where its packets came
/// from, so the private address rule is all that stands between a false
/// announcement and the app.
final class IosDiscovery implements PeerDiscovery {
  /// Creates a discovery that is not running yet.
  IosDiscovery();

  final _events = StreamController<DiscoveryEvent>.broadcast();
  late final _table = CandidateTable(_events.add);
  StreamSubscription<Object?>? _subscription;
  String? _name;
  int? _port;

  @override
  Stream<DiscoveryEvent> get events => _events.stream;

  @override
  Future<void> start({required int port}) async {
    checkPort(port);
    if (_port != null) throw StateError('Discovery is already running');
    _port = port;
    try {
      await _begin(port);
    } on Object {
      _port = null;
      rethrow;
    }
  }

  @override
  Future<void> stop() async {
    if (_port == null) return;
    _port = null;
    await _end();
  }

  Future<void> _begin(int port) async {
    final name = _name = Announcement.newName();
    // Listen first, so no event is lost.
    _subscription = discoveryEvents.receiveBroadcastStream().listen(
      _receive,
      onError: _fail,
    );
    try {
      await discoveryMethods.invokeMethod<void>('start', {
        'name': name,
        'port': port,
        'type': Announcement.serviceType,
        'text': [Announcement.versionEntry],
      });
    } on PlatformException catch (error) {
      await _end();
      throw _translate(error);
    } on Object {
      await _end();
      rethrow;
    }
  }

  Future<void> _end() async {
    await _subscription?.cancel();
    _subscription = null;
    _name = null;
    _table.clear();
    await discoveryMethods.invokeMethod<void>('stop');
  }

  /// Starts again under a new name, so the old one can't be followed here.
  Future<void> _changeNetwork() async {
    final port = _port;
    if (port == null) return;
    await _end();
    try {
      await _begin(port);
    } on Object catch (error) {
      _port = null;
      _events.addError(error);
    }
  }

  void _receive(Object? event) {
    if (event is! Map) return;
    switch (event['event']) {
      case 'found':
        _found(event);
      case 'lost':
        if (event['name'] case final String name) _table.forget(name);
      case 'networkChanged':
        unawaited(_changeNetwork());
    }
  }

  void _found(Map<Object?, Object?> event) {
    // Bonjour passes on what any device announced. Check all of it.
    if (event case {
      'name': final String name,
      'address': final String rawAddress,
      'port': final int port,
      'text': final List<Object?> text,
    }) {
      final address = InternetAddress.tryParse(rawAddress);
      if (name == _name ||
          !Announcement.isName(name) ||
          address == null ||
          !Announcement.isPrivateAddress(address) ||
          port < 1 ||
          port > 65535 ||
          !text.contains(Announcement.versionEntry)) {
        return;
      }
      _table.announce(
        Candidate(name: name, address: address, port: port),
        null,
      );
    }
  }

  void _fail(Object error) =>
      _events.addError(error is PlatformException ? _translate(error) : error);

  static Object _translate(PlatformException error) =>
      error.code == 'localNetworkDenied'
      ? const LocalNetworkAccessDenied()
      : error;
}
