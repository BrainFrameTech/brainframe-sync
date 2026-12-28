// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

@Timeout(Duration(seconds: 30))
library;

import 'dart:async';
import 'dart:io';

// Only the public API, as an app sees it.
import 'package:brainframe_sync/brainframe_sync.dart';
import 'package:test/test.dart';

/// The members of one ensemble, as the app would list them.
final class _Members implements ConnectionPolicy {
  _Members(this.ensemble, this.keys);

  final EnsembleId ensemble;
  final Set<ConnectionKey> keys;

  @override
  Future<Standing> standingOf(EnsembleId ensemble, ConnectionKey key) async =>
      ensemble == this.ensemble && keys.contains(key)
      ? Standing.member
      : Standing.stranger;

  @override
  Stream<ConnectionKey> membersOf(EnsembleId ensemble) =>
      Stream.fromIterable(ensemble == this.ensemble ? keys : const []);
}

/// A discovery that can't start.
final class _Broken implements PeerDiscovery {
  @override
  Stream<DiscoveryEvent> get events => const Stream.empty();

  @override
  Future<void> start({required int port}) async =>
      throw StateError('No network.');

  @override
  Future<void> stop() async {}
}

void main() {
  final ensemble = EnsembleId(const [1]);
  final loopback = InternetAddress.loopbackIPv4;
  late ConnectionKeyPair first;
  late ConnectionKeyPair second;
  late InMemoryNetwork network;
  final started = <SyncPeer>[];

  setUp(() async {
    first = await ConnectionKeyPair.generate();
    second = await ConnectionKeyPair.generate();
    network = InMemoryNetwork();
  });

  tearDown(() async {
    for (final peer in started) {
      await peer.close();
    }
    started.clear();
  });

  Future<(SyncPeer, Future<Connection>)> start(
    ConnectionKeyPair key,
    ConnectionPolicy policy,
  ) async {
    final connected = Completer<Connection>();
    final peer = await SyncPeer.start(
      engrams: () => [(ensemble: ensemble, key: key)],
      policy: policy,
      discovery: network.device(loopback),
      onConnection: connected.complete,
      onAppError: Error.throwWithStackTrace,
      address: loopback,
    );
    started.add(peer);
    return (peer, connected.future);
  }

  test('two devices find each other, connect, and exchange messages', () async {
    final (_, mine) = await start(
      first,
      _Members(ensemble, {second.publicKey}),
    );
    final (_, theirs) = await start(
      second,
      _Members(ensemble, {first.publicKey}),
    );
    final (a, b) = await (mine, theirs).wait;
    expect(a.remote, second.publicKey);
    expect(b.remote, first.publicKey);
    await a.send([1, 2, 3]);
    expect(await b.receive(), [1, 2, 3]);
    await b.send([4]);
    expect(await a.receive(), [4]);
  });

  for (final (host, what) in [
    ('127.0.0.1', 'an address'),
    ('localhost', 'a name'),
  ]) {
    test('with no discovery, a device calls $what it was given', () async {
      Future<(SyncPeer, Future<Connection>)> startAlone(
        ConnectionKeyPair key,
        ConnectionKeyPair other,
      ) async {
        final connected = Completer<Connection>();
        final peer = await SyncPeer.start(
          engrams: () => [(ensemble: ensemble, key: key)],
          policy: _Members(ensemble, {other.publicKey}),
          onConnection: connected.complete,
          onAppError: Error.throwWithStackTrace,
          address: loopback,
          hosted: true,
        );
        started.add(peer);
        return (peer, connected.future);
      }

      final (callee, theirs) = await startAlone(second, first);
      final (caller, mine) = await startAlone(first, second);
      // A hosted peer refuses a learned loopback address, but calls one a
      // person entered.
      expect(
        caller.addKnownAddress(
          '127.0.0.1',
          callee.port,
          source: AddressSource.learned,
        ),
        isFalse,
      );
      expect(
        caller.addKnownAddress(
          host,
          callee.port,
          source: AddressSource.enteredByPerson,
        ),
        isTrue,
      );
      final (a, b) = await (mine, theirs).wait;
      await a.send([7]);
      expect(await b.receive(), [7]);
      caller.removeKnownAddress(host, callee.port);
    });
  }

  test('a device that isn\'t a member is never connected', () async {
    final outsider = await ConnectionKeyPair.generate();
    final (firstPeer, _) = await start(
      first,
      _Members(ensemble, {second.publicKey}),
    );
    final (outsiderPeer, _) = await start(
      outsider,
      _Members(ensemble, {first.publicKey}),
    );
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(firstPeer.connections, 0);
    expect(outsiderPeer.connections, 0);
  });

  test('a removed member is cut off', () async {
    final policy = _Members(ensemble, {second.publicKey});
    final (peer, mine) = await start(first, policy);
    await start(second, _Members(ensemble, {first.publicKey}));
    final connection = await mine;
    policy.keys.clear();
    await peer.membershipChanged(ensemble);
    await connection.done;
    expect(peer.connections, 0);
  });

  test('closing closes every connection, and frees the port', () async {
    final (peer, mine) = await start(
      first,
      _Members(ensemble, {second.publicKey}),
    );
    await start(second, _Members(ensemble, {first.publicKey}));
    final connection = await mine;
    final port = peer.port;
    await peer.close();
    await connection.done;
    final again = await ServerSocket.bind(loopback, port);
    await again.close();
  });

  test('if discovery can\'t start, nothing is left listening', () async {
    final probe = await ServerSocket.bind(loopback, 0);
    final port = probe.port;
    await probe.close();
    final failed = SyncPeer.start(
      engrams: () => [(ensemble: ensemble, key: first)],
      policy: _Members(ensemble, {}),
      discovery: _Broken(),
      onConnection: (_) {},
      onAppError: Error.throwWithStackTrace,
      address: loopback,
      port: port,
    );
    await expectLater(failed, throwsStateError);
    final again = await ServerSocket.bind(loopback, port);
    await again.close();
  });

  test('if the port is taken, nothing is left running', () async {
    final taken = await ServerSocket.bind(loopback, 0);
    var listened = false;
    final discovery = network.device(loopback);
    discovery.events.listen((_) => listened = true);
    await expectLater(
      SyncPeer.start(
        engrams: () => [(ensemble: ensemble, key: first)],
        policy: _Members(ensemble, {}),
        discovery: discovery,
        onConnection: (_) {},
        onAppError: Error.throwWithStackTrace,
        address: loopback,
        port: taken.port,
      ),
      throwsA(isA<SocketException>()),
    );
    await taken.close();
    expect(listened, isFalse);
  });

  test('a connection key reads back from its text form', () async {
    final key = first.publicKey;
    expect(ConnectionKey.parse(key.toString()), key);
    expect(ConnectionKey.parse(' ${key.toString().toUpperCase()}\n'), key);
    expect(() => ConnectionKey.parse('00'), throwsFormatException);
    expect(
      () => ConnectionKey.parse('zz' * ConnectionKey.length),
      throwsFormatException,
    );
  });
}
