// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

@Timeout(Duration(seconds: 30))
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:brainframe_sync/src/connection/connection.dart';
import 'package:brainframe_sync/src/connection/connection_key.dart';
import 'package:brainframe_sync/src/connection/connection_manager.dart';
import 'package:brainframe_sync/src/connection/connection_policy.dart';
import 'package:brainframe_sync/src/connection/doorkeeper.dart';
import 'package:brainframe_sync/src/connection/ensemble_id.dart';
import 'package:brainframe_sync/src/connection/handshake.dart';
import 'package:brainframe_sync/src/connection/knock.dart';
import 'package:brainframe_sync/src/connection/secure_link.dart';
import 'package:brainframe_sync/src/connection/tcp.dart';
import 'package:test/test.dart';

final class _Members implements ConnectionPolicy {
  _Members(this.keys);

  final Set<ConnectionKey> keys;

  @override
  Stream<ConnectionKey> membersOf(EnsembleId ensemble) =>
      Stream.fromIterable(keys);

  @override
  Future<Standing> standingOf(EnsembleId ensemble, ConnectionKey key) async =>
      keys.contains(key) ? Standing.member : Standing.stranger;
}

void main() {
  final ensemble = EnsembleId(const [4, 2]);
  final loopback = InternetAddress.loopbackIPv4;
  late ConnectionKeyPair peer;
  late ConnectionKeyPair caller;
  late StreamController<AnsweredCall> answered;
  late Doorkeeper doorkeeper;
  late CallListener listener;

  setUp(() async {
    peer = await ConnectionKeyPair.generate();
    caller = await ConnectionKeyPair.generate();
    answered = StreamController();
    doorkeeper = Doorkeeper(
      engrams: () => [(ensemble: ensemble, key: peer)],
      policy: _Members({caller.publicKey}),
      onAppError: Error.throwWithStackTrace,
      onAnswered: answered.add,
    );
    listener = await CallListener.bind(answerer: doorkeeper, address: loopback);
  });

  tearDown(() => listener.close());

  Future<({ProvedPeer peer, SecureLink link})?> dial({Duration? timeout}) =>
      dialPeer(
        address: loopback,
        port: listener.port,
        targets: [(ensemble: ensemble, local: caller, remote: peer.publicKey)],
        timeout: timeout ?? const Duration(seconds: 10),
      );

  test('the system chooses the port', () {
    expect(listener.port, isNot(0));
  });

  test('a member connects over TCP, and messages go both ways', () async {
    final (dialed, call) = await (dial(), answered.stream.first).wait;
    expect(dialed!.peer.remote, peer.publicKey);
    expect(call.peer.remote, caller.publicKey);
    final theirs = SecureLink(
      line: call.line,
      input: call.input,
      session: call.peer.session,
    );
    await dialed.link.send([1, 2, 3]);
    expect(await theirs.receive(), [1, 2, 3]);
    await theirs.send(List.filled(50000, 9));
    expect(await dialed.link.receive(), hasLength(50000));
    dialed.link.close();
    expect(await theirs.receive(), isNull);
  });

  test('a stranger hears nothing, and the line closes', () async {
    final stranger = await ConnectionKeyPair.generate();
    final dialed = await dialPeer(
      address: loopback,
      port: listener.port,
      targets: [(ensemble: ensemble, local: stranger, remote: peer.publicKey)],
    );
    expect(dialed, isNull);
  });

  test(
    'a dial to a closed port, or one that never answers, gives up',
    () async {
      final closed = await ServerSocket.bind(loopback, 0);
      final port = closed.port;
      await closed.close();
      expect(
        await dialPeer(
          address: loopback,
          port: port,
          targets: [
            (ensemble: ensemble, local: caller, remote: peer.publicKey),
          ],
        ),
        isNull,
      );

      final silent = await ServerSocket.bind(loopback, 0);
      final accepted = <Socket>[];
      silent.listen(accepted.add);
      final watch = Stopwatch()..start();
      expect(
        await dialPeer(
          address: loopback,
          port: silent.port,
          targets: [
            (ensemble: ensemble, local: caller, remote: peer.publicKey),
          ],
          timeout: const Duration(milliseconds: 300),
        ),
        isNull,
      );
      expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
      for (final socket in accepted) {
        socket.destroy();
      }
      await silent.close();
    },
  );

  test('a dial with no one to call closes its socket and says why', () async {
    await expectLater(
      dialPeer(
        address: loopback,
        port: listener.port,
        targets: [
          (ensemble: ensemble, local: caller, remote: caller.publicKey),
        ],
      ),
      throwsArgumentError,
    );
  });

  test('a caller that resets mid-call stops nothing', () async {
    final rude = await Socket.connect(loopback, listener.port);
    final random = Random();
    rude.add([for (var i = 0; i < knockLength ~/ 2; i++) random.nextInt(256)]);
    await rude.flush();
    rude.destroy();
    await Future<void>.delayed(const Duration(milliseconds: 100));

    final (dialed, _) = await (dial(), answered.stream.first).wait;
    expect(dialed, isNotNull);
    dialed!.link.close();
  });

  test('closing the listener ends unproved calls', () async {
    final silent = await Socket.connect(loopback, listener.port);
    final ended = silent.drain<void>().then((_) => true, onError: (_) => true);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(doorkeeper.unproved, 1);
    await listener.close();
    expect(await ended, isTrue);
    expect(doorkeeper.unproved, 0);
    silent.destroy();
  });

  test('two managers connect over TCP, and messages go both ways', () async {
    final theirs = Completer<Connection>();
    final answering = ConnectionManager(
      engrams: () => [(ensemble: ensemble, key: peer)],
      policy: _Members({caller.publicKey}),
      onAppError: Error.throwWithStackTrace,
      onConnection: theirs.complete,
    );
    final managerListener = await CallListener.bind(
      answerer: answering,
      address: loopback,
    );
    final mine = Completer<Connection>();
    final calling = ConnectionManager(
      engrams: () => [(ensemble: ensemble, key: caller)],
      policy: _Members({peer.publicKey}),
      onAppError: Error.throwWithStackTrace,
      onConnection: mine.complete,
    );
    expect(
      await calling.call(
        address: loopback,
        port: managerListener.port,
        targets: [(ensemble: ensemble, local: caller, remote: peer.publicKey)],
      ),
      CallOutcome.answered,
    );
    final (a, b) = await (mine.future, theirs.future).wait;
    await a.send([1, 2, 3]);
    expect(await b.receive(), [1, 2, 3]);
    await b.send(List.filled(maxSyncMessage, 9));
    expect(await a.receive(), hasLength(maxSyncMessage));

    calling.close();
    expect(await b.receive(), isNull);
    await managerListener.close();
    expect(answering.count, 0);
  });

  test('a manager whose call finds no one gives up', () async {
    final closed = await ServerSocket.bind(loopback, 0);
    final port = closed.port;
    await closed.close();
    final calling = ConnectionManager(
      engrams: () => [(ensemble: ensemble, key: caller)],
      policy: _Members({peer.publicKey}),
      onAppError: Error.throwWithStackTrace,
      onConnection: (_) => fail('no connection expected'),
    );
    final targets = [
      (ensemble: ensemble, local: caller, remote: peer.publicKey),
    ];
    expect(
      await calling.call(address: loopback, port: port, targets: targets),
      CallOutcome.unreachable,
    );
    // A listener that isn't the peer: a stranger's silence.
    expect(
      await calling.call(
        address: loopback,
        port: listener.port,
        targets: [
          (
            ensemble: ensemble,
            local: caller,
            remote: (await ConnectionKeyPair.generate()).publicKey,
          ),
        ],
      ),
      CallOutcome.unanswered,
    );
    calling.close();
  });
}
