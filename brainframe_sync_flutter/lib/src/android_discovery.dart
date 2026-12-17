// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:io';

import 'package:brainframe_sync/brainframe_sync.dart';

import 'channels.dart';

/// [PeerDiscovery] on Android.
///
/// Android allows apps to use mDNS themselves, so this runs
/// `brainframe_sync`'s own mDNS code and adds what Android needs around it:
///
/// - **Local network access.** From Android 17, apps that target it must ask
///   the user. [start] asks if needed, and throws [LocalNetworkAccessDenied] if
///   the user refuses. An app that targets Android 17 must also declare
///   `android.permission.ACCESS_LOCAL_NETWORK` in its manifest.
/// - **A multicast lock.** Many phones drop multicast packets to save battery
///   unless an app holds one. It is held only while discovery runs.
/// - **Wi-Fi and Ethernet only**, so that a phone never announces itself on its
///   mobile data network.
final class AndroidDiscovery implements PeerDiscovery {
  /// Creates a discovery that is not running yet.
  ///
  /// [mdns] replaces the mDNS code, for tests.
  AndroidDiscovery({PeerDiscovery? mdns})
    : _mdns = mdns ?? MdnsDiscovery(includeInterface: isLocalNetworkInterface);

  final PeerDiscovery _mdns;
  bool _isRunning = false;

  @override
  Stream<DiscoveryEvent> get events => _mdns.events;

  @override
  Future<void> start({required int port}) async {
    checkPort(port);
    if (_isRunning) throw StateError('Discovery is already running');
    _isRunning = true;
    try {
      final access = await discoveryMethods.invokeMethod<String>(
        'requestLocalNetworkAccess',
      );
      if (access != 'granted') throw const LocalNetworkAccessDenied();
      await discoveryMethods.invokeMethod<void>('acquireMulticastLock');
      try {
        await _mdns.start(port: port);
      } on Object {
        await _releaseLock();
        rethrow;
      }
    } on Object {
      _isRunning = false;
      rethrow;
    }
  }

  @override
  Future<void> stop() async {
    if (!_isRunning) return;
    _isRunning = false;
    await _mdns.stop();
    await _releaseLock();
  }

  Future<void> _releaseLock() =>
      discoveryMethods.invokeMethod<void>('releaseMulticastLock');
}

/// Whether discovery should use [interface] on Android: Wi-Fi, Ethernet or the
/// phone's own hotspot, never mobile data or a VPN.
///
/// Android gives no interface types to Dart, so this goes by the names Android
/// devices use.
bool isLocalNetworkInterface(NetworkInterface interface) =>
    _localPrefixes.any(interface.name.startsWith);

const _localPrefixes = ['wlan', 'eth', 'swlan', 'ap'];
