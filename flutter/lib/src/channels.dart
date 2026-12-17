// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'package:flutter/services.dart';

/// Calls into the plugin's Kotlin and Swift code.
const discoveryMethods = MethodChannel('tech.brainframe.sync/discovery');

/// Events from the plugin's Swift code.
const discoveryEvents = EventChannel('tech.brainframe.sync/discovery/events');
