// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:brainframe_sync/src/connection/byte_reader.dart';
import 'package:brainframe_sync/src/connection/connection_key.dart';
import 'package:brainframe_sync/src/connection/connection_policy.dart';
import 'package:brainframe_sync/src/connection/ensemble_id.dart';
import 'package:brainframe_sync/src/connection/handshake.dart';
import 'package:brainframe_sync/src/connection/knock.dart';
import 'package:test/test.dart';

/// The app's answers, from a fixed list.
final class _Policy implements ConnectionPolicy {
  @override
  Stream<ConnectionKey> membersOf(EnsembleId ensemble) => const Stream.empty();

  _Policy(this.standings);

  final Map<(EnsembleId, ConnectionKey), Standing> standings;
  final askedAbout = <(EnsembleId, ConnectionKey)>[];
  Iterable<ConnectionKey> get asked => askedAbout.map((a) => a.$2);

  @override
  Future<Standing> standingOf(EnsembleId ensemble, ConnectionKey key) async {
    askedAbout.add((ensemble, key));
    return standings[(ensemble, key)] ?? Standing.stranger;
  }
}

/// A policy whose first answer comes only after the call is given up.
final class _GivingUp extends _Policy {
  _GivingUp(this._givenUp, super.standings);

  final Completer<void> _givenUp;

  @override
  Future<Standing> standingOf(EnsembleId ensemble, ConnectionKey key) async {
    if (!_givenUp.isCompleted) _givenUp.complete();
    return super.standingOf(ensemble, key);
  }
}

/// One direction of a connection, which remembers everything sent on it.
final class _Pipe implements Sink<List<int>> {
  final _controller = StreamController<List<int>>();
  final sent = <int>[];

  late final reader = ByteReader(_controller.stream);

  @override
  void add(List<int> data) {
    sent.addAll(data);
    _controller.add(data);
  }

  @override
  void close() => _controller.close();
}

final class SocketError implements Exception {
  const SocketError();
}

void main() {
  final ensemble = EnsembleId(const [1, 2, 3]);
  late ConnectionKeyPair caller;
  late ConnectionKeyPair peer;
  late _Pipe toPeer;
  late _Pipe toCaller;

  setUp(() async {
    caller = await ConnectionKeyPair.generate();
    peer = await ConnectionKeyPair.generate();
    toPeer = _Pipe();
    toCaller = _Pipe();
  });

  Future<ProvedPeer?> call({
    EnsembleId? as,
    ConnectionKeyPair? from,
    List<ConnectionKey>? members,
    List<KnockTarget>? targets,
  }) => callPeer(
    input: toCaller.reader,
    output: toPeer,
    targets:
        targets ??
        [
          for (final remote in members ?? [peer.publicKey])
            (ensemble: as ?? ensemble, local: from ?? caller, remote: remote),
        ],
  );

  Future<({ProvedPeer peer, Standing standing})?> answer(
    ConnectionPolicy policy, {
    List<LocalEngram>? engrams,
  }) => answerCall(
    input: toPeer.reader,
    output: toCaller,
    engrams: engrams ?? [(ensemble: ensemble, key: peer)],
    policy: policy,
  );

  test('a member calls and both ends are proved', () async {
    final policy = _Policy({(ensemble, caller.publicKey): Standing.member});
    final (calling, answering) = await (call(), answer(policy)).wait;

    expect(calling!.remote, peer.publicKey);
    expect(calling.ensemble, ensemble);
    expect(calling.local, same(caller));
    expect(answering!.standing, Standing.member);
    expect(answering.peer.remote, caller.publicKey);
    expect(answering.peer.local, same(peer));
    expect(answering.peer.session.handshakeHash, calling.session.handshakeHash);
    final sealed = await calling.session.encrypt([1, 2, 3]);
    expect(await answering.peer.session.decrypt(sealed), [1, 2, 3]);
    expect(toPeer.sent, hasLength(knockLength + confirmLength));
    expect(toCaller.sent, hasLength(answerLength));
  });

  test('an invited caller is reported as invited', () async {
    final policy = _Policy({(ensemble, caller.publicKey): Standing.invited});
    final (_, answering) = await (call(), answer(policy)).wait;
    expect(answering!.standing, Standing.invited);
  });

  group('every refusal sends nothing', () {
    Future<void> refused(
      Future<({ProvedPeer peer, Standing standing})?> answering,
    ) async {
      expect(await answering, isNull);
      expect(toCaller.sent, isEmpty);
    }

    _Policy member(EnsembleId e, ConnectionKey k) =>
        _Policy({(e, k): Standing.member});

    test('a stranger', () async {
      unawaited(call());
      await refused(answer(_Policy({})));
    });

    test('a removed member, which the app calls a stranger', () async {
      unawaited(call());
      await refused(
        answer(_Policy({(ensemble, caller.publicKey): Standing.stranger})),
      );
    });

    test('a member of another ensemble on this device', () async {
      final other = EnsembleId(const [9]);
      unawaited(call(as: other));
      await refused(answer(member(ensemble, caller.publicKey)));
    });

    test('a knock meant for another peer', () async {
      final elsewhere = await ConnectionKeyPair.generate();
      unawaited(call(members: [elsewhere.publicKey]));
      final policy = member(ensemble, caller.publicKey);
      await refused(answer(policy));
      expect(policy.asked, isEmpty);
    });

    test('random bytes', () async {
      final random = Random();
      toPeer.add([for (var i = 0; i < knockLength; i++) random.nextInt(256)]);
      await refused(answer(member(ensemble, caller.publicKey)));
    });

    test('a caller that hangs up before the knock is complete', () async {
      toPeer
        ..add(Uint8List(knockLength - 1))
        ..close();
      await refused(answer(member(ensemble, caller.publicKey)));
    });
  });

  test(
    'a recorded knock gets an answer, but never proves the caller',
    () async {
      final policy = _Policy({(ensemble, caller.publicKey): Standing.member});
      await (call(), answer(policy)).wait;
      final recorded = Uint8List.fromList(toPeer.sent.sublist(0, knockLength));

      for (final tail in [Uint8List(confirmLength), null]) {
        final replay = _Pipe();
        final back = _Pipe();
        replay.add(recorded);
        if (tail != null) {
          replay.add(tail);
        } else {
          replay.close();
        }
        final result = await answerCall(
          input: replay.reader,
          output: back,
          engrams: [(ensemble: ensemble, key: peer)],
          policy: policy,
        );
        expect(result, isNull);
        expect(back.sent, hasLength(answerLength));
      }
    },
  );

  test('the caller gives up on an answer it cannot read', () async {
    final calling = call();
    await toPeer.reader.read(knockLength);
    toCaller.add(Uint8List(answerLength));
    expect(await calling, isNull);
    expect(toPeer.sent, hasLength(knockLength));
  });

  test('a broken line ends the call at either end', () async {
    final calling = call();
    await toPeer.reader.read(knockLength);
    toCaller._controller.addError(const SocketError());
    expect(await calling, isNull);

    toPeer = _Pipe();
    final answering = answer(_Policy({}));
    toPeer._controller.addError(const SocketError());
    expect(await answering, isNull);
  });

  test('the policy is asked about the ensemble the knock is for', () async {
    final other = EnsembleId(const [9]);
    final otherKey = await ConnectionKeyPair.generate();
    final policy = _Policy({(ensemble, caller.publicKey): Standing.member});
    unawaited(call(as: other, members: [otherKey.publicKey]));
    final answering = await answer(
      policy,
      engrams: [
        (ensemble: ensemble, key: peer),
        (ensemble: other, key: otherKey),
      ],
    );
    expect(answering, isNull);
    expect(toCaller.sent, isEmpty);
    expect(policy.askedAbout, [(other, caller.publicKey)]);
  });

  test('the caller gives up when the line closes', () async {
    final calling = call();
    await toPeer.reader.read(knockLength);
    toCaller.close();
    expect(await calling, isNull);
  });

  test('a call finds the member among several', () async {
    final others = [
      for (var i = 0; i < 7; i++)
        (await ConnectionKeyPair.generate()).publicKey,
    ];
    final policy = _Policy({(ensemble, caller.publicKey): Standing.member});
    final (calling, answering) = await (
      call(members: [...others, peer.publicKey]),
      answer(policy),
    ).wait;
    expect(calling!.remote, peer.publicKey);
    expect(answering, isNotNull);
  });

  group('a knock for several engrams', () {
    final other = EnsembleId(const [9]);
    late ConnectionKeyPair callerThere;
    late ConnectionKeyPair peerThere;
    late List<LocalEngram> engrams;

    setUp(() async {
      callerThere = await ConnectionKeyPair.generate();
      peerThere = await ConnectionKeyPair.generate();
      engrams = [
        (ensemble: ensemble, key: peer),
        (ensemble: other, key: peerThere),
      ];
    });

    List<KnockTarget> both() => [
      (ensemble: ensemble, local: caller, remote: peer.publicKey),
      (ensemble: other, local: callerThere, remote: peerThere.publicKey),
    ];

    test('is answered for a later engram if the first is shared with a '
        'stranger', () async {
      final policy = _Policy({(other, callerThere.publicKey): Standing.member});
      final (calling, answering) = await (
        call(targets: both()),
        answer(policy, engrams: engrams),
      ).wait;
      expect(policy.askedAbout, [
        (ensemble, caller.publicKey),
        (other, callerThere.publicKey),
      ]);
      expect(calling!.ensemble, other);
      expect(calling.local, same(callerThere));
      expect(calling.remote, peerThere.publicKey);
      expect(answering!.peer.ensemble, other);
      expect(answering.peer.remote, callerThere.publicKey);
      expect(
        answering.peer.session.handshakeHash,
        calling.session.handshakeHash,
      );
    });

    test('is answered for one engram only, the same at both ends', () async {
      final policy = _Policy({
        (ensemble, caller.publicKey): Standing.member,
        (other, callerThere.publicKey): Standing.member,
      });
      final (calling, answering) = await (
        call(targets: both()),
        answer(policy, engrams: engrams),
      ).wait;
      expect(policy.askedAbout, [(ensemble, caller.publicKey)]);
      expect(calling!.ensemble, ensemble);
      expect(answering!.peer.ensemble, ensemble);
      expect(toCaller.sent, hasLength(answerLength));
    });

    test('stops asking once the call is given up', () async {
      final givenUp = Completer<void>();
      final policy = _GivingUp(givenUp, {
        (other, callerThere.publicKey): Standing.member,
      });
      unawaited(call(targets: both()));
      final answering = await answerCall(
        input: toPeer.reader,
        output: toCaller,
        engrams: engrams,
        policy: policy,
        givenUp: givenUp.future,
      );
      expect(answering, isNull);
      expect(policy.askedAbout, [(ensemble, caller.publicKey)]);
      expect(toCaller.sent, isEmpty);
    });

    test('where the peer shares only a later one', () async {
      final policy = _Policy({(other, callerThere.publicKey): Standing.member});
      final (calling, answering) = await (
        call(targets: both()),
        answer(policy, engrams: [(ensemble: other, key: peerThere)]),
      ).wait;
      expect(calling!.ensemble, other);
      expect(answering!.peer.ensemble, other);
    });
  });
}
