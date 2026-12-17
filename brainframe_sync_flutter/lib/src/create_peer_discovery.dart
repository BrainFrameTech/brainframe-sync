// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'package:brainframe_sync/brainframe_sync.dart';
import 'package:flutter/foundation.dart';

import 'android_discovery.dart';
import 'ios_discovery.dart';

/// The discovery that suits the platform the app runs on.
///
/// Android and iOS need this plugin. Desktops use `brainframe_sync`'s own
/// mDNS code directly. Throws an [UnsupportedError] on the web, which has no
/// way to use the local network.
PeerDiscovery createPeerDiscovery() {
  if (kIsWeb) throw UnsupportedError('Discovery is not available on the web');
  return switch (defaultTargetPlatform) {
    TargetPlatform.android => AndroidDiscovery(),
    TargetPlatform.iOS => IosDiscovery(),
    _ => MdnsDiscovery(),
  };
}
