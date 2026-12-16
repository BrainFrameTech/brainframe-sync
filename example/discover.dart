// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

// Announces this device on the local network and lists the peers it finds, until
// Ctrl+C. Run it on two devices on the same network:
//
//   dart run example/discover.dart

import 'dart:async';
import 'dart:io';

import 'package:brainframe_sync/brainframe_sync.dart';

Future<void> main() async {
  // Holds a real port to announce. There is nothing to talk about yet, so it
  // hangs up on anyone who connects.
  final server = await ServerSocket.bind(InternetAddress.anyIPv4, 0);
  server.listen((socket) => socket.destroy());

  final discovery = MdnsDiscovery();
  discovery.events.listen((event) {
    final change = switch (event) {
      CandidateFound() => 'found',
      CandidateLost() => 'lost ',
    };
    stdout.writeln('$change ${event.candidate}');
  });
  await discovery.start(port: server.port);
  stdout.writeln('Announcing port ${server.port}. Press Ctrl+C to stop.');

  await ProcessSignal.sigint.watch().first;
  await discovery.stop();
  exit(0);
}
