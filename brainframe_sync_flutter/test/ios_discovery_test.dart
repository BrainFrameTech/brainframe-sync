// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'package:brainframe_sync/brainframe_sync.dart';
import 'package:brainframe_sync_flutter/brainframe_sync_flutter.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const methods = MethodChannel('tech.brainframe.sync/discovery');
  const eventChannel = EventChannel('tech.brainframe.sync/discovery/events');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late List<MethodCall> calls;
  late MockStreamHandlerEventSink? sink;
  late PlatformException? startFailure;
  late List<DiscoveryEvent> events;
  late List<Object> errors;
  late IosDiscovery discovery;

  setUp(() {
    calls = [];
    sink = null;
    startFailure = null;
    events = [];
    errors = [];
    messenger.setMockMethodCallHandler(methods, (call) async {
      calls.add(call);
      if (call.method == 'start' && startFailure != null) throw startFailure!;
      return null;
    });
    messenger.setMockStreamHandler(
      eventChannel,
      MockStreamHandler.inline(
        onListen: (_, events) => sink = events,
        onCancel: (_) => sink = null,
      ),
    );
    discovery = IosDiscovery();
    discovery.events.listen(events.add, onError: errors.add);
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(methods, null);
    messenger.setMockStreamHandler(eventChannel, null);
  });

  final name = 'ab' * 16;

  Map<String, Object?> found({
    String? as,
    String address = '192.168.1.20',
    int port = 4242,
    List<String> text = const ['v=0'],
  }) => {
    'event': 'found',
    'name': as ?? name,
    'address': address,
    'port': port,
    'text': text,
  };

  Future<void> send(Object event) async {
    sink!.success(event);
    await pumpEventQueue();
  }

  String ownName() =>
      (calls.firstWhere((c) => c.method == 'start').arguments as Map)['name']
          as String;

  test('start sends the announcement the design describes', () async {
    await discovery.start(port: 4242);
    final arguments = calls.single.arguments as Map;
    expect(Announcement.isName(arguments['name'] as String), isTrue);
    expect(arguments['port'], 4242);
    expect(arguments['type'], '_brainframe._tcp');
    expect(arguments['text'], ['v=0']);
    await discovery.stop();
    expect(calls.last.method, 'stop');
    expect(sink, isNull);
  });

  test('a peer found and lost is reported', () async {
    await discovery.start(port: 1);
    await send(found());
    await send(found(address: '10.0.0.5'));
    expect(events, hasLength(2));
    expect(events.first.candidate.address.address, '192.168.1.20');
    expect(events.first.candidate.port, 4242);

    await send({'event': 'lost', 'name': name});
    expect(events.whereType<CandidateLost>(), hasLength(2));
    await discovery.stop();
  });

  test('what any device could announce is checked', () async {
    await discovery.start(port: 1);
    for (final event in [
      found(address: '8.8.8.8'),
      found(address: '127.0.0.1'),
      found(address: 'not an address'),
      found(port: 0),
      found(port: 70000),
      found(text: ['v=1']),
      found(as: 'bedroom-iphone'),
      found(as: ownName()),
      {'event': 'found', 'name': name},
      {'event': 'found', 'name': 7},
      {'event': 'surprise'},
      'not a map',
    ]) {
      await send(event);
    }
    expect(events, isEmpty);
    await discovery.stop();
  });

  test('a network change starts again under a new name', () async {
    await discovery.start(port: 1);
    await send(found());
    final first = ownName();
    await send({'event': 'networkChanged'});
    await pumpEventQueue();
    // Candidates from the old network are forgotten.
    expect(events, [isA<CandidateFound>(), isA<CandidateLost>()]);

    final starts = calls.where((c) => c.method == 'start').toList();
    expect(starts, hasLength(2));
    expect((starts.last.arguments as Map)['name'], isNot(first));
    expect(sink, isNotNull);
    await discovery.stop();
  });

  test('a failed restart after a network change is reported', () async {
    await discovery.start(port: 1);
    startFailure = PlatformException(code: 'bonjour');
    await send({'event': 'networkChanged'});
    await pumpEventQueue();
    expect(errors.single, isA<PlatformException>());
    await discovery.start(port: 1).then((_) {}, onError: (_) {});
  });

  test('a refusal becomes LocalNetworkAccessDenied', () async {
    startFailure = PlatformException(code: 'localNetworkDenied');
    await expectLater(
      discovery.start(port: 1),
      throwsA(isA<LocalNetworkAccessDenied>()),
    );
    expect(calls.last.method, 'stop');

    startFailure = PlatformException(code: 'bonjour');
    await expectLater(
      discovery.start(port: 1),
      throwsA(isA<PlatformException>()),
    );

    startFailure = null;
    await discovery.start(port: 1);
    sink!.error(code: 'localNetworkDenied');
    sink!.error(code: 'bonjour');
    await pumpEventQueue();
    expect(errors, [isA<LocalNetworkAccessDenied>(), isA<PlatformException>()]);
    await discovery.stop();
  });

  test('start and stop check how they are used', () async {
    await discovery.stop();
    expect(calls, isEmpty);
    await expectLater(discovery.start(port: 0), throwsRangeError);
    await discovery.start(port: 1);
    await expectLater(discovery.start(port: 1), throwsStateError);
    await discovery.stop();
  });
}
