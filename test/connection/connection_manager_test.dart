// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

@Timeout(Duration(minutes: 2))
library;

import 'dart:async';
import 'dart:io';

import 'package:brainframe_sync/src/connection/connection.dart';
import 'package:brainframe_sync/src/connection/connection_key.dart';
import 'package:brainframe_sync/src/connection/connection_manager.dart';
import 'package:brainframe_sync/src/connection/connection_policy.dart';
import 'package:brainframe_sync/src/connection/ensemble_id.dart';
import 'package:brainframe_sync/src/connection/knock.dart';
import 'package:brainframe_sync/src/connection/limits.dart';
import 'package:brainframe_sync/src/connection/secure_link.dart';
import 'package:brainframe_sync/src/connection/tcp.dart';
import 'package:fake_async/fake_async.dart';
import 'package:test/test.dart';

import 'line_pair.dart';

final class _Policy implements ConnectionPolicy {
  final standings = <(EnsembleId, ConnectionKey), Standing>{};

  /// Each answer after the first [honest] for a key is "stranger", as if the
  /// app removed it in between.
  int? honest;

  /// Whether the answers after the first [honest] throw instead.
  var fails = false;
  var _asked = 0;

  @override
  Future<Standing> standingOf(EnsembleId ensemble, ConnectionKey key) async {
    final honest = this.honest;
    if (honest != null && ++_asked > honest) {
      if (fails) throw StateError('The app failed.');
      return Standing.stranger;
    }
    return standings[(ensemble, key)] ?? Standing.stranger;
  }
}

/// A device, with one key in each of its ensembles.
final class _Device {
  _Device(this.address, this.keys);

  final String address;
  final Map<EnsembleId, ConnectionKeyPair> keys;
  final policy = _Policy();
  final connections = <Connection>[];

  /// This device's end of each line it opened.
  final lines = <PairedLine>[];
  late final ConnectionManager manager;

  List<LocalEngram> get engrams => [
    for (final MapEntry(:key, :value) in keys.entries)
      (ensemble: key, key: value),
  ];

  /// Starts its manager, which reaches the others in [network] by address.
  void start(
    Map<String, _Device> network, {
    ConnectionLimits limits = const ConnectionLimits(),
    Duration? latency,
  }) {
    manager = ConnectionManager(
      engrams: () => engrams,
      policy: policy,
      onConnection: connections.add,
      limits: limits,
      connect: (address, port) async {
        final other = network[address.address];
        if (other == null) return null;
        final (mine, theirs) = linePair(
          first: this.address,
          second: other.address,
          latency: latency,
        );
        other.manager.admit(theirs);
        lines.add(mine);
        return mine;
      },
    );
  }

  /// Lets [other] in, in every ensemble both are in.
  void welcome(_Device other) {
    for (final MapEntry(:key, :value) in other.keys.entries) {
      if (keys.containsKey(key)) {
        policy.standings[(key, value.publicKey)] = Standing.member;
      }
    }
  }

  /// Calls [other] for the [ensembles], or every one both are in.
  Future<bool> call(_Device other, [Iterable<EnsembleId>? ensembles]) =>
      manager.call(
        address: InternetAddress(other.address),
        port: 1,
        targets: [
          for (final ensemble in ensembles ?? keys.keys)
            if (other.keys[ensemble] case final theirs?)
              (
                ensemble: ensemble,
                local: keys[ensemble]!,
                remote: theirs.publicKey,
              ),
        ],
      );

  /// Its open connection to [other] in [ensemble], ready or not.
  Iterable<Connection> openTo(_Device other, EnsembleId ensemble) =>
      connections.where(
        (c) =>
            !c.isClosed &&
            c.ensemble == ensemble &&
            c.remote == other.keys[ensemble]!.publicKey,
      );
}

void main() {
  final one = EnsembleId(const [1]);
  final ensembles = [
    for (var i = 1; i <= 3; i++) EnsembleId([i]),
  ];
  late List<ConnectionKeyPair> keys;

  setUpAll(() async {
    keys = [for (var i = 0; i < 12; i++) await ConnectionKeyPair.generate()];
  });

  /// Two devices in the first [count] ensembles; the first has the lower key
  /// in each if [firstIsLower].
  (_Device, _Device) twoDevices({bool firstIsLower = true, int count = 1}) {
    final lower = <EnsembleId, ConnectionKeyPair>{};
    final higher = <EnsembleId, ConnectionKeyPair>{};
    for (var i = 0; i < count; i++) {
      final [a, b] = [keys[2 * i], keys[2 * i + 1]]
        ..sort((x, y) => x.publicKey.compareTo(y.publicKey));
      lower[ensembles[i]] = a;
      higher[ensembles[i]] = b;
    }
    final first = _Device('10.0.0.1', firstIsLower ? lower : higher);
    final second = _Device('10.0.0.2', firstIsLower ? higher : lower);
    first.welcome(second);
    second.welcome(first);
    return (first, second);
  }

  void start(
    List<_Device> devices, {
    ConnectionLimits limits = const ConnectionLimits(),
    Duration? latency,
  }) {
    final network = {for (final d in devices) d.address: d};
    for (final device in devices) {
      device.start(network, limits: limits, latency: latency);
    }
  }

  test('keys are ordered by their bytes, unsigned', () {
    final low = ConnectionKey([0x7f, ...List.filled(31, 0xff)]);
    final high = ConnectionKey([0x80, ...List.filled(31, 0)]);
    expect(low.compareTo(high), lessThan(0));
    expect(high.compareTo(low), greaterThan(0));
    expect(low.compareTo(ConnectionKey(low.bytes)), 0);
  });

  test('the limits are the ones decision 9 sets', () {
    const limits = ConnectionLimits();
    expect(limits.unprovedCalls, 16);
    expect(limits.unprovedFromOneAddress, 4);
    expect(limits.handshakeTime, const Duration(seconds: 10));
    expect(limits.failedCalls, 30);
    expect(limits.failureWindow, const Duration(minutes: 1));
    expect(limits.addressesRemembered, 256);
    expect(limits.places, 32);
    expect(limits.pingInterval, const Duration(seconds: 30));
    expect(limits.silence, const Duration(seconds: 90));
    expect(limits.idleTime, const Duration(minutes: 5));
  });

  for (final callerIsLower in [true, false]) {
    final who = callerIsLower ? 'lower' : 'higher';
    test('the $who key calls, and both ends get one ready connection', () {
      fakeAsync((async) {
        final (a, b) = twoDevices(firstIsLower: callerIsLower);
        start([a, b]);
        bool? proved;
        a.call(b).then((p) => proved = p);
        async.flushMicrotasks();
        expect(proved, isTrue);
        expect(a.connections, hasLength(1));
        expect(b.connections, hasLength(1));
        final [mine] = a.connections;
        final [theirs] = b.connections;
        expect(mine.handshakeHash, theirs.handshakeHash);
        expect(mine.isReady && theirs.isReady, isTrue);

        mine.send([1, 2, 3]);
        theirs.send([4]);
        final got = <List<int>?>[];
        theirs.receive().then(got.add);
        mine.receive().then(got.add);
        async.flushMicrotasks();
        expect(got, [
          [1, 2, 3],
          [4],
        ]);
      });
    });
  }

  group('two devices that call each other at once keep one connection', () {
    // Each hop takes 10 ms, and the second call starts up to 60 ms after the
    // first, so the knocks, answers and proofs cross in every order.
    for (final firstIsLower in [true, false]) {
      for (var gap = 0; gap <= 60; gap += 5) {
        final who = firstIsLower ? 'lower' : 'higher';
        test('the $who key first, the other $gap ms later', () {
          fakeAsync((async) {
            final (a, b) = twoDevices(firstIsLower: firstIsLower);
            start([a, b], latency: const Duration(milliseconds: 10));
            unawaited(a.call(b));
            async.elapse(Duration(milliseconds: gap));
            unawaited(b.call(a));
            // Long enough for any unready one to run out of time.
            async.elapse(const Duration(seconds: 11));

            expect(a.connections, hasLength(1), reason: 'handed to A once');
            expect(b.connections, hasLength(1), reason: 'handed to B once');
            final [mine] = a.connections;
            final [theirs] = b.connections;
            expect(mine.isClosed || theirs.isClosed, isFalse);
            expect(mine.handshakeHash, theirs.handshakeHash);
            expect(a.manager.count, 1);
            expect(b.manager.count, 1);

            // It works, and nothing else happens.
            mine.send([7]);
            List<int>? got;
            theirs.receive().then((m) => got = m);
            async.elapse(const Duration(minutes: 10));
            expect(got, [7]);
            expect(a.connections, hasLength(1));
            expect(mine.isClosed, isFalse);
          });
        });
      }
    }
  });

  for (final thiefIsLower in [true, false]) {
    test('a stolen key can\'t displace a working connection '
        '(the thief has the ${thiefIsLower ? 'lower' : 'higher'} key)', () {
      fakeAsync((async) {
        final (a, b) = twoDevices(firstIsLower: thiefIsLower);
        final thief = _Device('10.6.6.6', a.keys)..welcome(b);
        start([a, b, thief]);
        a.call(b);
        async.flushMicrotasks();
        final [working] = b.connections;

        thief.call(b);
        async.elapse(const Duration(seconds: 11));
        expect(b.connections, [working]);
        expect(working.isClosed, isFalse);
        expect(b.manager.count, 1);
      });
    });
  }

  test('a knock is answered for an engram not yet connected', () {
    fakeAsync((async) {
      final (a, b) = twoDevices(count: 2);
      start([a, b]);
      a.call(b, [ensembles[0]]);
      async.flushMicrotasks();

      // Straight over a line, so the knock holds both engrams.
      final (mine, theirs) = linePair();
      a.manager.admit(theirs);
      PlacedCall? placed;
      callOver(
        mine,
        targets: [
          for (final e in ensembles.take(2))
            (ensemble: e, local: b.keys[e]!, remote: a.keys[e]!.publicKey),
        ],
      ).then((p) => placed = p);
      async.flushMicrotasks();
      expect(placed!.peer.ensemble, ensembles[1]);
    });
  });

  test('a knock only for connected engrams ends as a duplicate, not a '
      'failure', () {
    fakeAsync((async) {
      final (a, b) = twoDevices();
      start([a, b]);
      a.call(b);
      async.flushMicrotasks();

      // More than the 30 failures that would get the address refused.
      for (var i = 0; i < 31; i++) {
        final (mine, theirs) = linePair();
        a.manager.admit(theirs);
        PlacedCall? placed;
        callOver(
          mine,
          targets: [
            (
              ensemble: one,
              local: b.keys[one]!,
              remote: a.keys[one]!.publicKey,
            ),
          ],
        ).then((p) => placed = p);
        async.flushMicrotasks();
        expect(placed, isNotNull);
        async.elapse(const Duration(seconds: 1));
        expect(mine.destroyed, isTrue);
      }
      expect(a.connections, hasLength(1));
      expect(a.connections.single.isClosed, isFalse);
    });
  });

  group('pings and silence', () {
    test('a quiet connection stays open', () {
      fakeAsync((async) {
        final (a, b) = twoDevices();
        start([a, b], latency: const Duration(milliseconds: 10));
        a.call(b);
        async.elapse(const Duration(hours: 1));
        expect(a.connections.single.isClosed, isFalse);
        expect(b.connections.single.isClosed, isFalse);
      });
    });

    test('a connection that hears nothing for 90 seconds is dropped', () {
      fakeAsync((async) {
        final (a, b) = twoDevices();
        start([a, b]);
        a.call(b);
        async.elapse(const Duration(minutes: 5));
        final [mine] = a.connections;

        // What A sends stops arriving, though both ends think the line open.
        a.lines.single.silenced = true;
        async.elapse(const Duration(seconds: 89));
        expect(b.connections.single.isClosed, isFalse);
        async.elapse(const Duration(seconds: 1));
        expect(b.connections.single.isClosed, isTrue);
        expect(mine.isClosed, isTrue);
        expect(a.manager.count, 0);
        expect(b.manager.count, 0);
      });
    });

    test('a slow app is not taken for silence', () {
      fakeAsync((async) {
        final (a, b) = twoDevices();
        start([a, b]);
        a.call(b);
        async.flushMicrotasks();
        final [mine] = a.connections;
        final [theirs] = b.connections;
        mine.send([1]);
        mine.send([2]);
        async.elapse(const Duration(minutes: 10));
        expect(theirs.isClosed, isFalse);
        final got = <List<int>?>[];
        theirs.receive().then(got.add);
        async.flushMicrotasks();
        theirs.receive().then(got.add);
        async.flushMicrotasks();
        expect(got, [
          [1],
          [2],
        ]);
      });
    });
  });

  group('the places take turns', () {
    const two = ConnectionLimits(places: 2);

    test('with every place busy, a new connection is refused', () {
      fakeAsync((async) {
        final (a, b) = twoDevices(count: 3);
        start([a, b], limits: two);
        a.call(b, [ensembles[0]]);
        a.call(b, [ensembles[1]]);
        async.flushMicrotasks();
        async.elapse(const Duration(minutes: 4));
        a.call(b, [ensembles[2]]);
        async.elapse(const Duration(seconds: 11));
        expect(a.manager.count, 2);
        expect(b.manager.count, 2);
        expect(a.openTo(b, ensembles[2]), isEmpty);
        expect(b.openTo(a, ensembles[2]), isEmpty);
        expect(a.openTo(b, ensembles[0]), hasLength(1));
        expect(a.openTo(b, ensembles[1]), hasLength(1));
      });
    });

    test('the one quiet longest gives up its place, pings not counting', () {
      fakeAsync((async) {
        final (a, b) = twoDevices(count: 3);
        start([a, b], limits: two, latency: const Duration(milliseconds: 10));
        a.call(b, [ensembles[0]]);
        async.elapse(const Duration(seconds: 1));
        a.call(b, [ensembles[1]]);
        async.elapse(const Duration(minutes: 1));
        // The first sends, so the second is quiet longest.
        a.openTo(b, ensembles[0]).single.send([1]);
        async.elapse(const Duration(minutes: 6));

        a.call(b, [ensembles[2]]);
        async.elapse(const Duration(seconds: 11));
        for (final (me, them) in [(a, b), (b, a)]) {
          expect(me.manager.count, 2);
          expect(me.openTo(them, ensembles[0]), hasLength(1));
          expect(me.openTo(them, ensembles[1]), isEmpty);
          expect(me.openTo(them, ensembles[2]), hasLength(1));
        }
        // One close for one new connection.
        expect(a.connections.where((c) => c.isClosed), hasLength(1));
      });
    });
  });

  group('the app decides who stays', () {
    test('a member the app removes is cut off at once', () {
      fakeAsync((async) {
        final (a, b) = twoDevices();
        start([a, b]);
        a.call(b);
        async.flushMicrotasks();
        b.policy.standings.clear();
        b.manager.membershipChanged(one);
        async.flushMicrotasks();
        expect(b.connections.single.isClosed, isTrue);
        expect(a.connections.single.isClosed, isTrue);
      });
    });

    test('a change of standing is kept', () {
      fakeAsync((async) {
        final (a, b) = twoDevices();
        start([a, b]);
        a.call(b);
        async.flushMicrotasks();
        b.policy.standings.updateAll((_, _) => Standing.invited);
        b.manager.membershipChanged(one);
        async.flushMicrotasks();
        expect(b.connections.single.standing, Standing.invited);
        expect(b.connections.single.isClosed, isFalse);
      });
    });

    test('a removal between the answer and the proof is caught', () {
      fakeAsync((async) {
        final (a, b) = twoDevices();
        b.policy.honest = 1;
        start([a, b]);
        a.call(b);
        async.elapse(const Duration(seconds: 1));
        expect(b.connections, isEmpty);
        expect(b.manager.count, 0);
        expect(a.manager.count, 0);
      });
    });
  });

  group('a peer that breaks the protocol is cut off', () {
    // A raw peer: proved, but sending whatever the test says.
    void raw({required bool rawIsLower, required List<List<int>> messages}) {
      fakeAsync((async) {
        final (a, b) = twoDevices(firstIsLower: rawIsLower);
        b.start({});
        final (mine, theirs) = linePair();
        b.manager.admit(theirs);
        PlacedCall? placed;
        callOver(
          mine,
          targets: [
            (
              ensemble: one,
              local: a.keys[one]!,
              remote: b.keys[one]!.publicKey,
            ),
          ],
        ).then((p) => placed = p);
        async.flushMicrotasks();
        final link = SecureLink(
          line: placed!.line,
          input: placed!.input,
          session: placed!.peer.session,
        );
        expect(b.manager.count, 1);
        for (final message in messages) {
          link.send(message).ignore();
        }
        async.flushMicrotasks();
        expect(b.manager.count, 0);
        expect(mine.destroyed, isTrue);
      });
    }

    test('a sync message before "ready"', () {
      raw(
        rawIsLower: true,
        messages: [
          [2, 1],
        ],
      );
    });

    test('"ready" from the peer with the higher key', () {
      raw(
        rawIsLower: false,
        messages: [
          [1],
        ],
      );
    });

    test('"ready" sent twice', () {
      raw(
        rawIsLower: true,
        messages: [
          [1],
          [1],
        ],
      );
    });

    test('"ready" that carries something', () {
      raw(
        rawIsLower: true,
        messages: [
          [1, 0],
        ],
      );
    });

    test('a ping that carries something', () {
      raw(
        rawIsLower: false,
        messages: [
          [0, 0],
        ],
      );
    });

    test('a message of an unknown type, or none', () {
      raw(
        rawIsLower: false,
        messages: [
          [3],
        ],
      );
      raw(rawIsLower: false, messages: [<int>[]]);
    });

    test('a chooser that never says "ready" is dropped after 10 seconds', () {
      fakeAsync((async) {
        final (a, b) = twoDevices();
        b.start({});
        final (mine, theirs) = linePair();
        b.manager.admit(theirs);
        callOver(
          mine,
          targets: [
            (
              ensemble: one,
              local: a.keys[one]!,
              remote: b.keys[one]!.publicKey,
            ),
          ],
        );
        async.elapse(const Duration(milliseconds: 9999));
        expect(b.manager.count, 1);
        async.elapse(const Duration(milliseconds: 1));
        expect(b.manager.count, 0);
        expect(b.connections, isEmpty);
      });
    });
  });

  test('closing the manager closes everything and leaves no timers', () {
    fakeAsync((async) {
      final (a, b) = twoDevices(count: 2);
      start([a, b]);
      a.call(b);
      async.flushMicrotasks();
      a.call(b);
      async.flushMicrotasks();
      expect(a.manager.count, 2);
      a.manager.close();
      b.manager.close();
      async.flushMicrotasks();
      expect(a.connections.every((c) => c.isClosed), isTrue);
      expect(b.connections.every((c) => c.isClosed), isTrue);
      expect(async.pendingTimers, isEmpty);
      bool? proved;
      a.call(b).then((p) => proved = p);
      async.flushMicrotasks();
      expect(proved, isFalse);
    });
  });

  test('what the app may send and receive', () {
    fakeAsync((async) {
      final (a, b) = twoDevices();
      start([a, b]);
      a.call(b);
      async.flushMicrotasks();
      final [mine] = a.connections;
      final [theirs] = b.connections;
      expect(mine.ensemble, one);
      expect(mine.local, same(a.keys[one]));
      expect(mine.remote, b.keys[one]!.publicKey);
      expect(mine.address.address, '10.0.0.2');
      expect(mine.standing, Standing.member);
      expect(a.manager.ready, [mine]);
      expect(a.manager.isConnected(one, b.keys[one]!.publicKey), isTrue);

      expect(
        () => mine.send(List.filled(maxSyncMessage + 1, 0)),
        throwsArgumentError,
      );
      theirs.receive();
      expect(theirs.receive, throwsStateError);
      bool? done;
      theirs.done.then((_) => done = true);
      mine.close();
      async.flushMicrotasks();
      expect(done, isTrue);
      expect(theirs.isClosed, isTrue);
      expect(theirs.receive(), completion(isNull));
      expect(() => theirs.send([1]), throwsStateError);
      async.flushMicrotasks();
    });
  });

  test('a connection not yet ready is not handed to the app', () {
    fakeAsync((async) {
      final (a, b) = twoDevices(firstIsLower: false);
      a.start({});
      final (mine, theirs) = linePair();
      a.manager.admit(theirs);
      callOver(
        mine,
        targets: [
          (ensemble: one, local: b.keys[one]!, remote: a.keys[one]!.publicKey),
        ],
      );
      async.flushMicrotasks();
      // A has the higher key, and this raw caller never says "ready".
      expect(a.manager.count, 1);
      expect(a.manager.ready, isEmpty);
    });
  });

  test('pings wait one at a time for a peer that stops reading', () {
    fakeAsync((async) {
      final (a, b) = twoDevices();
      start([a, b]);
      a.call(b);
      async.flushMicrotasks();
      final [mine] = a.connections;
      final [theirs] = b.connections;
      // B's app stops taking messages, so B stops reading, and what A sends
      // backs up. B still pings, so A hears it, and neither end drops.
      mine.send([1]);
      async.flushMicrotasks();
      a.lines.single.stalled = true;
      async.elapse(const Duration(hours: 1));
      expect(mine.isClosed || theirs.isClosed, isFalse);
      expect(mine.unsent, 1);
    });
  });

  test('an error from the app while registering a call ends it, and is '
      'reported', () {
    final errors = <Object>[];
    runZonedGuarded(() {
      fakeAsync((async) {
        final (a, b) = twoDevices();
        start([a, b]);
        b.policy.honest = 1;
        b.policy.fails = true;
        a.call(b);
        async.elapse(const Duration(seconds: 1));
        expect(a.manager.count, 0);
        expect(b.manager.count, 0);
      });
    }, (error, _) => errors.add(error));
    expect(errors, [isA<StateError>()]);
  });

  group('two full devices that call each other at once still connect', () {
    const two = ConnectionLimits(places: 2);
    for (final firstIsLower in [true, false]) {
      for (var gap = 0; gap <= 60; gap += 10) {
        final who = firstIsLower ? 'lower' : 'higher';
        test('the $who key first, the other $gap ms later', () {
          fakeAsync((async) {
            final (a, b) = twoDevices(firstIsLower: firstIsLower, count: 3);
            start(
              [a, b],
              limits: two,
              latency: const Duration(milliseconds: 10),
            );
            a.call(b, [ensembles[0]]);
            async.elapse(const Duration(seconds: 1));
            a.call(b, [ensembles[1]]);
            async.elapse(const Duration(minutes: 6));

            unawaited(a.call(b, [ensembles[2]]));
            async.elapse(Duration(milliseconds: gap));
            unawaited(b.call(a, [ensembles[2]]));
            async.elapse(const Duration(seconds: 11));
            for (final (me, them) in [(a, b), (b, a)]) {
              expect(me.openTo(them, ensembles[2]), hasLength(1));
              expect(me.manager.count, 2);
              expect(
                me.connections.where((c) => c.isClosed),
                hasLength(1),
                reason: 'one close for one new connection',
              );
            }
          });
        });
      }
    }
  });

  test(
    'one peer and ensemble take one place, with at most two connections',
    () {
      fakeAsync((async) {
        final (a, b) = twoDevices(firstIsLower: false);
        final c = _Device('10.0.0.3', {one: keys[11]})..welcome(a);
        a.welcome(c);
        start([a, b, c], limits: const ConnectionLimits(places: 2));
        // B has the lower key, and opens connections it never makes ready.
        for (var i = 0; i < 5; i++) {
          final (mine, theirs) = linePair();
          a.manager.admit(theirs);
          callOver(
            mine,
            targets: [
              (
                ensemble: one,
                local: b.keys[one]!,
                remote: a.keys[one]!.publicKey,
              ),
            ],
          );
          async.flushMicrotasks();
        }
        expect(a.manager.count, 2);
        expect(a.manager.places, 1);
        c.call(a);
        async.flushMicrotasks();
        expect(a.openTo(c, one), hasLength(1));
      });
    },
  );

  test('a send after the connection closes fails and leaves no timers', () {
    fakeAsync((async) {
      final (a, b) = twoDevices();
      start([a, b]);
      a.call(b);
      async.flushMicrotasks();
      final [mine] = a.connections;
      b.manager.close();
      async.flushMicrotasks();
      expect(mine.isClosed, isTrue);
      expect(() => mine.send([1]), throwsStateError);
      async.elapse(const Duration(hours: 1));
      a.manager.close();
      expect(async.pendingTimers, isEmpty);
    });
  });

  test('giving up a place closes every connection that shares it', () {
    fakeAsync((async) {
      // A has the higher key, so a duplicate from B waits at A for "ready".
      final (a, b) = twoDevices(firstIsLower: false, count: 3);
      // Only A is full, so A is the one that makes room.
      final network = {a.address: a, b.address: b};
      a.start(network, limits: const ConnectionLimits(places: 2));
      b.start(network);
      b.call(a, [ensembles[0]]);
      async.flushMicrotasks();
      async.elapse(const Duration(minutes: 6));
      b.call(a, [ensembles[1]]);
      async.flushMicrotasks();
      final (mine, theirs) = linePair();
      a.manager.admit(theirs);
      callOver(
        mine,
        targets: [
          (
            ensemble: ensembles[0],
            local: b.keys[ensembles[0]]!,
            remote: a.keys[ensembles[0]]!.publicKey,
          ),
        ],
      );
      async.flushMicrotasks();
      expect(a.manager.count, 3);
      expect(a.manager.places, 2);

      b.call(a, [ensembles[2]]);
      async.flushMicrotasks();
      expect(a.manager.places, 2);
      expect(a.manager.count, 2);
      expect(mine.destroyed, isTrue);
    });
  });
}
