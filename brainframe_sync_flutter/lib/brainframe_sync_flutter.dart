// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

/// Peer discovery for `brainframe_sync` on Android and iOS.
///
/// Call [createPeerDiscovery] to get the right implementation for the
/// platform the app runs on.
library;

export 'src/android_discovery.dart';
export 'src/create_peer_discovery.dart';
export 'src/ios_discovery.dart';
