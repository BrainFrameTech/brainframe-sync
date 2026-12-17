// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:io';

import 'package:brainframe_sync/brainframe_sync.dart';
import 'package:brainframe_sync_flutter/brainframe_sync_flutter.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('tech.brainframe.sync/discovery');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<String> calls;
  late String access;

  setUp(() {
    calls = [];
    access = 'granted';
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return call.method == 'requestLocalNetworkAccess' ? access : null;
    });
  });

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('the lock is held exactly while discovery runs', () async {
    final network = InMemoryNetwork();
    final other = network.device(InternetAddress('10.0.0.2'));
    final discovery = AndroidDiscovery(
      mdns: network.device(InternetAddress('10.0.0.1')),
    );
    final events = <DiscoveryEvent>[];
    discovery.events.listen(events.add);

    await other.start(port: 2);
    await discovery.start(port: 1);
    expect(calls, ['requestLocalNetworkAccess', 'acquireMulticastLock']);
    await pumpEventQueue();
    expect(events.single, isA<CandidateFound>());

    await discovery.stop();
    await discovery.stop();
    expect(calls.last, 'releaseMulticastLock');
    expect(calls.where((call) => call == 'releaseMulticastLock'), hasLength(1));
  });

  test('a refusal stops discovery from starting', () async {
    access = 'denied';
    final discovery = AndroidDiscovery(
      mdns: InMemoryNetwork().device(InternetAddress('10.0.0.1')),
    );
    await expectLater(
      discovery.start(port: 1),
      throwsA(isA<LocalNetworkAccessDenied>()),
    );
    expect(calls, ['requestLocalNetworkAccess']);

    access = 'granted';
    await discovery.start(port: 1);
    await discovery.stop();
  });

  test('the lock is released if mDNS fails to start', () async {
    final discovery = AndroidDiscovery(mdns: _FailingDiscovery());
    await expectLater(
      discovery.start(port: 1),
      throwsA(isA<SocketException>()),
    );
    expect(calls.last, 'releaseMulticastLock');
    await expectLater(
      discovery.start(port: 1),
      throwsA(isA<SocketException>()),
    );
  });

  test('start checks how it is used', () async {
    final discovery = AndroidDiscovery(
      mdns: InMemoryNetwork().device(InternetAddress('10.0.0.1')),
    );
    await expectLater(discovery.start(port: 0), throwsRangeError);
    await discovery.start(port: 1);
    await expectLater(discovery.start(port: 1), throwsStateError);
    await discovery.stop();
  });

  test('only Wi-Fi, Ethernet and hotspot interfaces are used', () async {
    final names = {
      for (final name in [
        'wlan0',
        'eth0',
        'swlan0',
        'ap0',
        'rmnet_data0',
        'ccmni0',
        'tun0',
        'dummy0',
      ])
        name: isLocalNetworkInterface(_FakeInterface(name)),
    };
    expect(names.entries.where((e) => e.value).map((e) => e.key), [
      'wlan0',
      'eth0',
      'swlan0',
      'ap0',
    ]);
    // The real default, which only differs in the interfaces it gets.
    expect(AndroidDiscovery(), isA<PeerDiscovery>());
  });
}

class _FailingDiscovery implements PeerDiscovery {
  @override
  Stream<DiscoveryEvent> get events => const Stream.empty();

  @override
  Future<void> start({required int port}) async =>
      throw const SocketException('port in use');

  @override
  Future<void> stop() async {}
}

class _FakeInterface implements NetworkInterface {
  _FakeInterface(this.name);

  @override
  final String name;

  @override
  List<InternetAddress> get addresses => [];

  @override
  int get index => 0;
}
