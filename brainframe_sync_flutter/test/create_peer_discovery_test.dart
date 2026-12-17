// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'package:brainframe_sync/brainframe_sync.dart';
import 'package:brainframe_sync_flutter/brainframe_sync_flutter.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('each platform gets its own discovery', () {
    Type on(TargetPlatform platform) {
      debugDefaultTargetPlatformOverride = platform;
      try {
        return createPeerDiscovery().runtimeType;
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    }

    expect(on(TargetPlatform.android), AndroidDiscovery);
    expect(on(TargetPlatform.iOS), IosDiscovery);
    expect(on(TargetPlatform.linux), MdnsDiscovery);
    expect(on(TargetPlatform.windows), MdnsDiscovery);
    expect(on(TargetPlatform.macOS), MdnsDiscovery);
  });
}
