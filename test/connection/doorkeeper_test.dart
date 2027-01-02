// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

// Stops a test left waiting. One spinning inside fakeAsync never yields to
// be stopped, so such a test is better kept short.
@Timeout(Duration(minutes: 1))
library;

import 'dart:async';
import 'dart:math';

import 'package:brainframe_sync/src/connection/connection_key.dart';
import 'package:brainframe_sync/src/connection/connection_policy.dart';
import 'package:brainframe_sync/src/connection/doorkeeper.dart';
import 'package:brainframe_sync/src/connection/ensemble_id.dart';
import 'package:brainframe_sync/src/connection/handshake.dart';
import 'package:brainframe_sync/src/connection/knock.dart';
import 'package:brainframe_sync/src/connection/limits.dart';
import 'package:fake_async/fake_async.dart';
import 'package:test/test.dart';

import 'fake_line.dart';

/// Members, and callers whose answer is held back until [release].
final class _Policy implements ConnectionPolicy {
  @override
  Stream<ConnectionKey> membersOf(EnsembleId ensemble) => const Stream.empty();

  final members = <ConnectionKey>{};
  final held = <ConnectionKey>{};
  final _waiting = <Completer<Standing>>[];

  void release() {
    for (final waiting in _waiting) {
      waiting.complete(Standing.member);
    }
  }

  @override
  Future<Standing> standingOf(EnsembleId ensemble, ConnectionKey key) {
    if (held.contains(key)) {
      final waiting = Completer<Standing>();
      _waiting.add(waiting);
      return waiting.future;
    }
    return Future.value(
      members.contains(key) ? Standing.member : Standing.stranger,
    );
  }
}

void main() {
  final ensemble = EnsembleId(const [1]);
  const limits = ConnectionLimits();
  late ConnectionKeyPair peer;
  late List<ConnectionKeyPair> callers;
  late _Policy policy;
  late List<AnsweredCall> answered;
  Doorkeeper? made;
  // Made on first use, inside the test's fakeAsync, so that its futures run
  // on the fake clock.
  Doorkeeper doorkeeper() => made ??= Doorkeeper(
    engrams: () => [(ensemble: ensemble, key: peer)],
    policy: policy,
    onAnswered: answered.add,
    onAppError: Error.throwWithStackTrace,
  );

  setUp(() async {
    peer = await ConnectionKeyPair.generate();
    callers = [for (var i = 0; i < 3; i++) await ConnectionKeyPair.generate()];
    policy = _Policy()..members.addAll(callers.map((c) => c.publicKey));
    answered = [];
    made = null;
  });

  /// A call arriving from [address]; with [from], a real one that can prove
  /// itself, which reports whether it did.
  (FakeLine, Future<ProvedPeer?>?) arrive(
    String address, {
    ConnectionKeyPair? from,
  }) {
    final line = FakeLine(address);
    doorkeeper().admit(line);
    if (from == null) return (line, null);
    final calling = callPeer(
      input: line.replies,
      output: _Sender(line),
      targets: [(ensemble: ensemble, local: from, remote: peer.publicKey)],
    );
    return (line, calling);
  }

  void sendRandom(FakeLine line) {
    final random = Random(1);
    line.send([for (var i = 0; i < knockLength; i++) random.nextInt(256)]);
  }

  test('a member is answered and handed on, and its place freed', () {
    fakeAsync((async) {
      final (line, calling) = arrive('10.0.0.1', from: callers[0]);
      ProvedPeer? proved;
      calling!.then((p) => proved = p);
      async.flushMicrotasks();
      expect(proved, isNotNull);
      expect(answered.single.peer.remote, callers[0].publicKey);
      expect(answered.single.line, same(line));
      expect(doorkeeper().unproved, 0);
      expect(line.destroyed, isFalse);
      expect(async.pendingTimers, isEmpty);
    });
  });

  test('16 places in all, then calls are refused unread', () {
    fakeAsync((async) {
      final silent = [
        for (var i = 0; i < 16; i++) arrive('10.0.${i ~/ 4}.1').$1,
      ];
      async.flushMicrotasks();
      expect(doorkeeper().unproved, 16);
      final (extra, _) = arrive('10.9.9.9');
      expect(extra.destroyed, isTrue);
      expect(extra.listened, isFalse);

      // Once places free up, a newcomer from another address gets in.
      async.elapse(limits.handshakeTime);
      expect(silent.every((line) => line.destroyed), isTrue);
      final (_, calling) = arrive('10.9.9.9', from: callers[0]);
      ProvedPeer? proved;
      calling!.then((p) => proved = p);
      async.flushMicrotasks();
      expect(proved, isNotNull);
    });
  });

  test('4 places for one address', () {
    fakeAsync((async) {
      for (var i = 0; i < 4; i++) {
        arrive('10.0.0.1');
      }
      final (fifth, _) = arrive('10.0.0.1');
      expect(fifth.destroyed, isTrue);
      expect(fifth.listened, isFalse);
      final (other, _) = arrive('10.0.0.2');
      expect(other.destroyed, isFalse);
    });
  });

  test('a caller has 3 seconds for each of its messages', () {
    fakeAsync((async) {
      expect(limits.callerTime, const Duration(seconds: 3));
      final (silent, _) = arrive('10.0.0.1');
      final (knocking, _) = arrive('10.0.0.2');
      // A real knock, answered, but the proof never follows.
      final knock = Knock.start([
        (ensemble: ensemble, local: callers[0], remote: peer.publicKey),
      ]);
      async.flushMicrotasks();
      knock.then((k) => knocking.send(k.message));
      async.flushMicrotasks();
      expect(knocking.added, hasLength(1));

      async.elapse(limits.callerTime - const Duration(milliseconds: 1));
      expect(silent.destroyed, isFalse);
      expect(knocking.destroyed, isFalse);
      async.elapse(const Duration(milliseconds: 1));
      expect(silent.destroyed, isTrue);
      expect(knocking.destroyed, isTrue);
      expect(doorkeeper().unproved, 0);
      expect(answered, isEmpty);
    });
  });

  test('an address holding its places in silence is soon refused', () {
    fakeAsync((async) {
      // Each silent call fails after 3 seconds, so its 4 places make 30
      // failures within 24 seconds, not the 24 a minute of 10 seconds each.
      var refusedAt = -1;
      var live = <FakeLine>[];
      for (var second = 0; second < 60 && refusedAt < 0; second++) {
        // A new call whenever one of its places is free.
        live = [
          for (final line in live)
            if (!line.destroyed) line,
        ];
        while (refusedAt < 0 && live.length < limits.unprovedFromOneAddress) {
          final (line, _) = arrive('10.0.0.1');
          if (line.destroyed) refusedAt = second;
          live.add(line);
        }
        async.elapse(const Duration(seconds: 1));
      }
      expect(refusedAt, inInclusiveRange(0, 24));
      final (other, _) = arrive('10.0.0.2');
      expect(other.destroyed, isFalse);
    });
  });

  test('after 30 failures in a minute, an address is refused unread', () {
    fakeAsync((async) {
      expect(limits.failedCalls, 30);
      for (var i = 0; i < limits.failedCalls; i++) {
        final (line, _) = arrive('10.0.0.1');
        sendRandom(line);
        async.flushMicrotasks();
        expect(line.destroyed, isTrue);
      }
      final (refused, _) = arrive('10.0.0.1');
      expect(refused.destroyed, isTrue);
      expect(refused.listened, isFalse);
      final (other, _) = arrive('10.0.0.2');
      expect(other.destroyed, isFalse);

      async.elapse(limits.failureWindow);
      final (again, _) = arrive('10.0.0.1');
      expect(again.destroyed, isFalse);
    });
  });

  test('strangers and callers who hang up count as failures', () {
    fakeAsync((async) {
      final stranger = ConnectionKeyPair.generate();
      async.flushMicrotasks();
      final half = limits.failedCalls ~/ 2;
      for (var i = 0; i < half; i++) {
        final (line, calling) = arrive('10.0.0.1');
        line.hangUp();
        async.flushMicrotasks();
      }
      late ConnectionKeyPair outsider;
      stranger.then((s) => outsider = s);
      async.flushMicrotasks();
      for (var i = half; i < limits.failedCalls; i++) {
        arrive('10.0.0.1', from: outsider);
        async.flushMicrotasks();
      }
      final (refused, _) = arrive('10.0.0.1');
      expect(refused.listened, isFalse);
    });
  });

  test('failures are remembered for at most 256 addresses', () {
    fakeAsync((async) {
      for (var i = 0; i < 300; i++) {
        final (line, _) = arrive('10.1.${i ~/ 250}.${i % 250}');
        line.hangUp();
        async.flushMicrotasks();
      }
      expect(doorkeeper().addressesWithFailures, 256);
      expect(async.pendingTimers, hasLength(256));
    });
  });

  test('a silent caller holds up nobody', () {
    fakeAsync((async) {
      arrive('10.0.0.1');
      final (_, calling) = arrive('10.0.0.2', from: callers[0]);
      ProvedPeer? proved;
      calling!.then((p) => proved = p);
      async.flushMicrotasks();
      expect(proved, isNotNull);
    });
  });

  test(
    'an app that never answers holds the turn no longer than 10 seconds',
    () {
      fakeAsync((async) {
        policy.held.add(callers[0].publicKey);
        arrive('10.0.0.1', from: callers[0]);
        async.flushMicrotasks();

        async.elapse(const Duration(seconds: 5));
        final (_, calling) = arrive('10.0.0.2', from: callers[1]);
        ProvedPeer? proved;
        calling!.then((p) => proved = p);
        async.flushMicrotasks();
        expect(proved, isNull);

        async.elapse(const Duration(seconds: 5));
        expect(proved, isNotNull);
        // The answer that comes too late changes nothing.
        policy.release();
        async.flushMicrotasks();
        expect(answered, hasLength(1));
      });
    },
  );

  test('at most 16 questions to the app are left waiting, those given up '
      'included', () {
    fakeAsync((async) {
      policy.held.add(callers[0].publicKey);
      for (var i = 0; i < 20; i++) {
        arrive('10.0.$i.1', from: callers[0]);
        async.elapse(const Duration(seconds: 10));
      }
      expect(policy._waiting, hasLength(16));

      // A member is refused too, until the app answers.
      final (_, refused) = arrive('10.1.0.1', from: callers[1]);
      ProvedPeer? proved;
      refused!.then((p) => proved = p);
      async.elapse(const Duration(seconds: 10));
      expect(proved, isNull);
      expect(policy._waiting, hasLength(16));

      policy.release();
      async.flushMicrotasks();
      final (_, calling) = arrive('10.1.0.2', from: callers[1]);
      calling!.then((p) => proved = p);
      async.flushMicrotasks();
      expect(proved, isNotNull);
    });
  });

  test('closing ends every unproved call and leaves no timers', () {
    fakeAsync((async) {
      final waiting = [for (var i = 0; i < 3; i++) arrive('10.0.0.$i').$1];
      final (failed, _) = arrive('10.0.0.9');
      failed.hangUp();
      async.flushMicrotasks();
      doorkeeper().close();
      expect(waiting.every((line) => line.destroyed), isTrue);
      expect(doorkeeper().unproved, 0);
      // Each call's wait for its caller stops as the call is given up.
      async.flushMicrotasks();
      expect(async.pendingTimers, isEmpty);
      final (late, _) = arrive('10.0.0.5');
      expect(late.destroyed, isTrue);
    });
  });

  test("an error from the app's policy fails the call and is reported", () {
    fakeAsync((async) {
      final errors = <Object>[];
      final failing = Doorkeeper(
        engrams: () => [(ensemble: ensemble, key: peer)],
        policy: _Failing(),
        onAnswered: answered.add,
        onAppError: (error, _) => errors.add(error),
      );
      final line = FakeLine('10.0.0.1');
      failing.admit(line);
      callPeer(
        input: line.replies,
        output: _Sender(line),
        targets: [
          (ensemble: ensemble, local: callers[0], remote: peer.publicKey),
        ],
      );
      async.flushMicrotasks();
      expect(line.destroyed, isTrue);
      expect(failing.unproved, 0);
      expect(errors, [isA<_AppBug>()]);
    });
  });
}

final class _AppBug implements Exception {}

final class _Failing implements ConnectionPolicy {
  @override
  Stream<ConnectionKey> membersOf(EnsembleId ensemble) => const Stream.empty();

  @override
  Future<Standing> standingOf(EnsembleId ensemble, ConnectionKey key) =>
      Future.error(_AppBug());
}

/// The caller's side of a [FakeLine]: what it adds reaches the doorkeeper.
final class _Sender implements Sink<List<int>> {
  _Sender(this._line);

  final FakeLine _line;

  @override
  void add(List<int> data) => _line.send(data);

  @override
  void close() => _line.hangUp();
}
