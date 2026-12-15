// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:io';

import 'package:brainframe_sync/brainframe_sync.dart';
import 'package:test/test.dart';

void main() {
  test('devices on one pretend network see each other come and go', () async {
    final network = InMemoryNetwork();
    final a = network.device(InternetAddress('10.0.0.1'));
    final b = network.device(InternetAddress('10.0.0.2'));
    final seenByA = <DiscoveryEvent>[];
    final seenByB = <DiscoveryEvent>[];
    a.events.listen(seenByA.add);
    b.events.listen(seenByB.add);

    await a.start(port: 1);
    await b.start(port: 2);
    await b.stop();
    await b.stop();
    await pumpEventQueue();

    expect(seenByA, [isA<CandidateFound>(), isA<CandidateLost>()]);
    expect(seenByB, [isA<CandidateFound>(), isA<CandidateLost>()]);
    expect(seenByA.first.candidate, seenByA.last.candidate);
    expect(seenByA.first.candidate.hashCode, seenByA.last.candidate.hashCode);
    expect('${seenByA.first.candidate}', startsWith('10.0.0.2:2 ('));
    await expectLater(a.start(port: 1), throwsStateError);
  });
}
