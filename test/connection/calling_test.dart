// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

@Timeout(Duration(minutes: 3))
library;

import 'dart:io';

import 'package:brainframe_sync/src/connection/connection_key.dart';
import 'package:brainframe_sync/src/connection/connection_policy.dart';
import 'package:brainframe_sync/src/connection/ensemble_id.dart';
import 'package:brainframe_sync/src/connection/limits.dart';
import 'package:brainframe_sync/src/discovery/peer_discovery.dart';
import 'package:fake_async/fake_async.dart';
import 'package:test/test.dart';

import 'devices.dart';

void main() {
  final ensembles = [
    for (var i = 0; i < 12; i++) EnsembleId([i + 1]),
  ];
  late List<ConnectionKeyPair> keys;
  var used = 0;

  setUpAll(() async {
    keys = [for (var i = 0; i < 360; i++) await ConnectionKeyPair.generate()];
  });
  setUp(() => used = 0);

  ConnectionKeyPair key() => keys[used++];

  /// A device at [address] in [count] ensembles, or those given.
  Device device(String address, {int count = 1, List<EnsembleId>? only}) =>
      Device(address, {
        for (final e in only ?? ensembles.take(count)) e: key(),
      });

  /// Makes [a] and [b] welcome each other, in every ensemble they share.
  void befriend(Device a, Device b) {
    a.welcome(b);
    b.welcome(a);
  }

  /// Members of [ensemble] on no device present: [a] calls them in vain.
  void absentMembers(Device a, EnsembleId ensemble, int count) {
    for (var i = 0; i < count; i++) {
      a.policy.standings[(ensemble, key().publicKey)] = Standing.member;
    }
  }

  void startAll(
    List<Device> devices, {
    ConnectionLimits limits = const ConnectionLimits(),
    Duration? latency,
  }) {
    final network = {for (final d in devices) (d.address, d.port): d};
    for (final d in devices) {
      d.start(network, limits: limits, latency: latency);
    }
  }

  /// The times at which [device] opens lines, from now.
  List<Duration> dials(Device device, FakeAsync async) {
    final times = <Duration>[];
    final start = async.elapsed;
    device.onDial = () => times.add(async.elapsed - start);
    return times;
  }

  test('the limits for calling out are the ones decision 9 sets', () {
    const limits = ConnectionLimits();
    expect(limits.callsInProgress, 4);
    expect(limits.failedKnocks, 15);
    expect(limits.firstWait, const Duration(seconds: 30));
    expect(limits.longestWait, const Duration(hours: 1));
    expect(limits.membersRemembered, 4096);
    expect(limits.missTime, const Duration(hours: 1));
    expect(limits.retryJitter, const Duration(seconds: 30));
    expect(limits.refreshInterval, const Duration(hours: 1));
  });

  test('a device found is called for every engram both are in, 8 to a knock '
      'and again after each answer', () {
    fakeAsync((async) {
      final a = device('10.0.0.1', count: 10);
      final b = device('10.0.0.2', count: 10);
      befriend(a, b);
      startAll([a, b]);
      a.discover(b);
      async.elapse(const Duration(seconds: 1));
      expect(a.manager.places, 10);
      expect(b.manager.places, 10);
      expect(a.lines, hasLength(10), reason: 'one knock for each answer');
    });
  });

  group('a neighbour that shares some engrams', () {
    late Device a;
    late Device b;

    /// [a] is in three engrams, [b] in the first only. The other two have
    /// members on no device here.
    void neighbours() {
      a = device('10.0.0.1', count: 3);
      b = device('10.0.0.2', only: [ensembles[0]]);
      befriend(a, b);
      absentMembers(a, ensembles[1], 1);
      absentMembers(a, ensembles[2], 1);
      startAll([a, b]);
    }

    test('is connected, and the members not there are remembered', () {
      fakeAsync((async) {
        neighbours();
        final times = dials(a, async);
        a.discover(b);
        async.elapse(const Duration(seconds: 1));
        expect(a.manager.places, 1);
        expect(times, hasLength(2), reason: 'one answered, one missed');
        expect(a.manager.misses, 2);

        // Found again: nothing is left to call, so no line opens.
        async.elapse(const Duration(minutes: 1));
        a.discover(b);
        async.elapse(const Duration(minutes: 1));
        expect(times, hasLength(2));
      });
    });

    test('misses are tried again after an hour, not before', () {
      fakeAsync((async) {
        neighbours();
        final times = dials(a, async);
        a.discover(b);
        async.elapse(const Duration(minutes: 59));
        expect(times, hasLength(2));
        async.elapse(const Duration(minutes: 2));
        expect(times, hasLength(3));
        expect(times.last, greaterThanOrEqualTo(const Duration(hours: 1)));
      });
    });

    test('a different device announced there is tried afresh, but no sooner '
        'than 30 seconds after the last round', () {
      fakeAsync((async) {
        neighbours();
        final times = dials(a, async);
        a.discover(b);
        async.elapse(const Duration(seconds: 1));
        b.name = 'restarted';
        a.discover(b);
        async.elapse(const Duration(seconds: 28));
        expect(times, hasLength(2));
        async.elapse(const Duration(seconds: 2));
        expect(times, hasLength(3));
        expect(a.manager.misses, 2);
      });
    });

    test('hourly rounds for the missing members don\'t hold back the rest', () {
      fakeAsync((async) {
        neighbours();
        a.discover(b);
        async.elapse(const Duration(hours: 9));
        expect(a.manager.places, 1);
        b.connections.single.close();
        async.elapse(const Duration(minutes: 6));
        expect(a.manager.places, 1, reason: 'called again after 5 minutes');
        b.connections.last.close();
        async.elapse(const Duration(minutes: 1));
        a.manager.wantsToSend(ensembles[0]);
        async.elapse(const Duration(seconds: 1));
        expect(a.manager.places, 1, reason: 'called at once');
      });
    });

    test('a change of network during a knock forgets that knock', () {
      fakeAsync((async) {
        a = device('10.0.0.1', count: 2);
        b = device('10.0.0.2', only: [ensembles[0]]);
        befriend(a, b);
        absentMembers(a, ensembles[1], 1);
        startAll([a, b], latency: const Duration(milliseconds: 100));
        // B answers last, so the knock for the missing member is first.
        a.policy.standings.remove((
          ensembles[0],
          b.keys[ensembles[0]]!.publicKey,
        ));
        a.discover(b);
        async.elapse(const Duration(milliseconds: 50));
        a.manager.networkChanged();
        async.elapse(const Duration(seconds: 20));
        expect(a.manager.misses, 0);
      });
    });

    test('a change of network forgets what was learned', () {
      fakeAsync((async) {
        neighbours();
        final times = dials(a, async);
        a.discover(b);
        async.elapse(const Duration(seconds: 1));
        a.manager.networkChanged();
        expect(a.manager.misses, 0);
        a.discover(b);
        async.elapse(const Duration(seconds: 1));
        expect(times, hasLength(3));
      });
    });
  });

  group('the wait before calling again', () {
    test('grows after each round where nothing answered, to an hour', () {
      fakeAsync((async) {
        final a = device('10.0.0.1');
        final b = device('10.0.0.2');
        befriend(a, b);
        startAll([a, b]);
        b.listening = false;
        final times = dials(a, async);
        // Found again every second, for six hours.
        for (var i = 0; i < 6 * 3600; i++) {
          a.discover(b);
          async.elapse(const Duration(seconds: 1));
        }
        final gaps = [
          for (var i = 1; i < times.length; i++)
            (times[i] - times[i - 1]).inSeconds,
        ];
        expect(gaps.take(8), [30, 60, 120, 240, 480, 960, 1920, 3600]);
        expect(gaps.skip(8), everyElement(3600));
      });
    });

    test('grows too when the device there answers for nobody', () {
      fakeAsync((async) {
        final a = device('10.0.0.1');
        final s = device('10.0.0.2');
        startAll([a, s]);
        final times = dials(a, async);
        // Each round knocks for one new member, whom S doesn't know, asked
        // for as soon as the last round ends.
        for (var i = 0; i < 4; i++) {
          absentMembers(a, ensembles[0], 1);
          a.discover(s);
          final knocks = times.length;
          for (var t = 0; t < 600 && times.length == knocks; t++) {
            async.elapse(const Duration(seconds: 1));
          }
        }
        expect(
          [for (var i = 1; i < times.length; i++) times[i] - times[i - 1]],
          [
            const Duration(seconds: 30),
            const Duration(seconds: 60),
            const Duration(seconds: 120),
          ],
        );
      });
    });

    test('ends once the right device answers', () {
      fakeAsync((async) {
        final a = device('10.0.0.1');
        final b = device('10.0.0.2');
        befriend(a, b);
        startAll([a, b]);
        b.listening = false;
        final times = dials(a, async);
        for (var i = 0; i < 100; i++) {
          a.discover(b);
          async.elapse(const Duration(seconds: 1));
        }
        expect(times, hasLength(3), reason: 'at 0, 30 and 90 seconds');

        // B starts listening, and the next round, after 2 more minutes,
        // answers.
        b.listening = true;
        for (var i = 0; i < 120; i++) {
          a.discover(b);
          async.elapse(const Duration(seconds: 1));
        }
        expect(a.manager.places, 1);

        // The wait starts again from 30 seconds: B stops listening and drops
        // the connection, so the call 5 minutes on fails, and the next comes
        // 30 seconds after it, not 4 minutes.
        b.listening = false;
        b.connections.single.close();
        async.elapse(const Duration(minutes: 5, seconds: 31));
        expect(a.manager.places, 0);
        b.listening = true;
        for (var i = 0; i < 31; i++) {
          a.discover(b);
          async.elapse(const Duration(seconds: 1));
        }
        expect(a.manager.places, 1);
      });
    });

    test('forged announcements start no more than one round in 30 seconds', () {
      fakeAsync((async) {
        final a = device('10.0.0.1');
        final s = device('10.0.0.2');
        a.welcome(s);
        startAll([a, s]);
        final times = dials(a, async);
        for (var i = 0; i < 120; i++) {
          s.name = 'forged $i';
          a.discover(s);
          async.elapse(const Duration(seconds: 1));
        }
        expect(times.length, lessThanOrEqualTo(5));
        for (var i = 1; i < times.length; i++) {
          expect(
            times[i] - times[i - 1],
            greaterThanOrEqualTo(const Duration(seconds: 30)),
          );
        }
      });
    });
  });

  test('the knock budget keeps a caller under the other side\'s limit', () {
    fakeAsync((async) {
      // 299 members on no device here, then B, last: 38 knocks in all, more
      // than the 30 failures B allows in a minute.
      final a = device('10.0.0.1');
      final b = device('10.0.0.2');
      absentMembers(a, ensembles[0], 299);
      befriend(a, b);
      startAll([a, b]);
      a.discover(b);
      async.elapse(const Duration(minutes: 1));
      expect(a.manager.places, 0, reason: 'paused after 15 failed knocks');
      async.elapse(const Duration(minutes: 3));
      expect(a.manager.places, 1);
      expect(a.manager.misses, 299);
    });
  });

  test('no more than 4 calls are in progress at once', () {
    fakeAsync((async) {
      final a = device('10.0.0.1', count: 6);
      final others = [
        for (var i = 0; i < 6; i++) device('10.0.1.$i', only: [ensembles[i]]),
      ];
      for (final other in others) {
        befriend(a, other);
      }
      startAll([a, ...others], latency: const Duration(milliseconds: 50));
      for (final other in others) {
        a.discover(other);
      }
      var most = 0;
      for (var i = 0; i < 2000; i++) {
        async.elapse(const Duration(milliseconds: 1));
        if (a.manager.calling > most) most = a.manager.calling;
      }
      expect(most, 4);
      expect(a.manager.places, 6);
    });
  });

  test('two devices on one address, at different ports, are told apart', () {
    fakeAsync((async) {
      final a = device('10.0.0.1', count: 2);
      final b = device('10.0.0.2', only: [ensembles[0]]);
      final c = device('10.0.0.2', only: [ensembles[1]])..port = 2;
      befriend(a, b);
      befriend(a, c);
      startAll([a, b, c]);
      // B is found first: C's member is a miss at B's port, not at C's.
      a.discover(b);
      async.elapse(const Duration(seconds: 1));
      a.discover(c);
      async.elapse(const Duration(seconds: 31));
      expect(a.manager.places, 2);
    });
  });

  test('a full device with no idle place doesn\'t call', () {
    fakeAsync((async) {
      final a = device('10.0.0.1', count: 2);
      final b = device('10.0.0.2', only: [ensembles[1]]);
      final c = device('10.0.0.3', only: [ensembles[0]]);
      befriend(a, b);
      befriend(a, c);
      startAll([a, b, c], limits: const ConnectionLimits(places: 1));
      a.discover(c);
      async.elapse(const Duration(seconds: 1));
      final busy = a.connections.single;
      final times = dials(a, async);
      a.discover(b);
      for (var i = 0; i < 60; i++) {
        busy.send([1]);
        async.elapse(const Duration(seconds: 1));
      }
      expect(times, isEmpty);
      expect(a.manager.heldBack, 1);
    });
  });

  test('devices found stop at the limit, and one lost is called no more', () {
    fakeAsync((async) {
      final a = device('10.0.0.1');
      final others = [for (var i = 0; i < 3; i++) device('10.0.1.$i')];
      absentMembers(a, ensembles[0], 1);
      startAll([
        a,
        ...others,
      ], limits: const ConnectionLimits(addressesRemembered: 2));
      for (final other in others) {
        a.discover(other);
      }
      async.elapse(const Duration(seconds: 1));
      // The second is lost; the first was forgotten to make room.
      a.manager.discovered(
        CandidateLost(
          Candidate(
            name: others[1].name,
            address: InternetAddress(others[1].address),
            port: others[1].port,
          ),
        ),
      );
      a.dialled.clear();
      // The misses expire, and only the third is called again.
      async.elapse(const Duration(hours: 2));
      expect(a.dialled.toSet(), {'10.0.1.2'});
    });
  });

  test('a round asked for during another runs once that one ends', () {
    fakeAsync((async) {
      final a = device('10.0.0.1', count: 2);
      final b = device('10.0.0.2', count: 2);
      befriend(a, b);
      startAll([a, b], latency: const Duration(milliseconds: 10));
      a.discover(b);
      async.elapse(const Duration(milliseconds: 5));
      a.discover(b);
      async.elapse(const Duration(minutes: 1));
      expect(a.manager.places, 2);
      expect(a.manager.calling, 0);
    });
  });

  test('a member refused here for want of a place is held back', () {
    fakeAsync((async) {
      final a = device('10.0.0.1', count: 2);
      final b = device('10.0.0.2', only: [ensembles[0]]);
      final c = device('10.0.0.3', only: [ensembles[1]]);
      befriend(a, b);
      befriend(a, c);
      final network = {
        for (final d in [a, b, c]) (d.address, d.port): d,
      };
      const limits = ConnectionLimits(places: 1);
      // A's calls are slow, so B's call to A fills A's one place first.
      a.start(
        network,
        limits: limits,
        latency: const Duration(milliseconds: 50),
      );
      b.start(network, limits: limits);
      c.start(network, limits: limits);
      a.discover(c);
      b.discover(a);
      async.elapse(const Duration(seconds: 1));
      expect(a.manager.places, 1);
      expect(a.openTo(b, ensembles[0]), hasLength(1));
      expect(a.manager.heldBack, 1, reason: 'C, refused here');
    });
  });

  test('engrams lost together are called again at different times', () {
    fakeAsync((async) {
      final a = device('10.0.0.1');
      final b = device('10.0.0.2');
      befriend(a, b);
      startAll([a, b]);
      a.discover(b);
      async.elapse(const Duration(seconds: 1));
      final times = dials(a, async);
      b.connections.single.close();
      async.elapse(const Duration(minutes: 6));
      expect(times, hasLength(1));
      expect(times.single, greaterThan(const Duration(minutes: 5)));
    });
  });

  test('a round asked for during another runs after it, for what changed', () {
    fakeAsync((async) {
      final a = device('10.0.0.1');
      final b = device('10.0.0.2', count: 2);
      befriend(a, b);
      startAll([a, b], latency: const Duration(milliseconds: 100));
      a.discover(b);
      async.elapse(const Duration(milliseconds: 50));
      // A joins a second engram while its round is under way.
      a.keys[ensembles[1]] = key();
      befriend(a, b);
      a.discover(b);
      async.elapse(const Duration(minutes: 1));
      expect(a.manager.places, 2);
    });
  });

  test('misses stop at the limit', () {
    fakeAsync((async) {
      final a = device('10.0.0.1');
      final b = device('10.0.0.2', only: [ensembles[1]]);
      absentMembers(a, ensembles[0], 30);
      startAll([a, b], limits: const ConnectionLimits(membersRemembered: 20));
      a.discover(b);
      async.elapse(const Duration(seconds: 1));
      expect(a.manager.misses, 20);
    });
  });

  group('losing a connection', () {
    late Device a;
    late Device b;

    void connected(FakeAsync async) {
      a = device('10.0.0.1');
      b = device('10.0.0.2');
      befriend(a, b);
      startAll([a, b]);
      a.discover(b);
      async.elapse(const Duration(seconds: 1));
      expect(a.manager.places, 1);
    }

    test('calls again after 5 minutes, and up to 30 seconds more', () {
      fakeAsync((async) {
        connected(async);
        b.connections.single.close();
        async.flushMicrotasks();
        expect(a.manager.places, 0);
        expect(a.manager.heldBack, 1);
        async.elapse(const Duration(minutes: 5) - const Duration(seconds: 1));
        expect(a.manager.places, 0);
        async.elapse(const Duration(seconds: 32));
        expect(a.manager.places, 1);
      });
    });

    test('closing on purpose holds nothing back', () {
      fakeAsync((async) {
        connected(async);
        final times = dials(a, async);
        a.policy.standings.clear();
        a.manager.membershipChanged(ensembles[0]);
        async.flushMicrotasks();
        expect(a.manager.places, 0);
        expect(a.manager.heldBack, 0);
        async.elapse(const Duration(minutes: 30));
        expect(times, isEmpty);
      });
    });

    test('the app\'s wish to send calls at once, held back or not', () {
      fakeAsync((async) {
        connected(async);
        b.connections.single.close();
        async.elapse(const Duration(minutes: 1));
        expect(a.manager.heldBack, 1);
        a.manager.wantsToSend(ensembles[0]);
        async.elapse(const Duration(seconds: 1));
        expect(a.manager.places, 1);
        expect(a.manager.heldBack, 0);
      });
    });
  });

  test('two devices that find each other at once keep one connection, and '
      'then call no more (N119)', () {
    fakeAsync((async) {
      final a = device('10.0.0.1', count: 3);
      final b = device('10.0.0.2', count: 3);
      befriend(a, b);
      startAll([a, b], latency: const Duration(milliseconds: 10));
      a.discover(b);
      b.discover(a);
      async.elapse(const Duration(seconds: 11));
      expect(a.manager.places, 3);
      expect(b.manager.places, 3);
      expect(a.connections, hasLength(3));
      expect(b.connections, hasLength(3));
      final dialled = (a: dials(a, async), b: dials(b, async));
      for (var i = 0; i < 3 * 60; i++) {
        a.discover(b);
        b.discover(a);
        async.elapse(const Duration(minutes: 1));
      }
      expect(dialled.a, isEmpty);
      expect(dialled.b, isEmpty);
      expect(a.connections.where((c) => c.isClosed), isEmpty);
    });
  });

  test('two full devices take turns, so every engram is connected', () {
    fakeAsync((async) {
      // Scaled down: 6 engrams and 4 places, as 40 would be with 32.
      final a = device('10.0.0.1', count: 6);
      final b = device('10.0.0.2', count: 6);
      befriend(a, b);
      startAll([a, b], limits: const ConnectionLimits(places: 4));
      a.discover(b);
      b.discover(a);
      final seen = <EnsembleId>{};
      var most = 0;
      for (var i = 0; i < 60; i++) {
        async.elapse(const Duration(minutes: 1));
        for (final device in [a, b]) {
          expect(device.manager.places, lessThanOrEqualTo(4));
          if (device.manager.count > most) most = device.manager.count;
        }
        seen.addAll(
          a.connections.where((c) => !c.isClosed).map((c) => c.ensemble),
        );
      }
      expect(seen, hasLength(6), reason: 'every engram had a turn');
      expect(most, lessThanOrEqualTo(4));
      // About 2 engrams swap in every 5 minutes, for an hour: no storm.
      expect(a.connections.length, lessThanOrEqualTo(4 + 2 * 14));
    });
  });

  test('a round to a device that refuses every place still ends', () {
    fakeAsync((async) {
      final a = device('10.0.0.1', count: 3);
      final b = device('10.0.0.2', count: 3);
      final c = device('10.0.0.3', only: [ensembles[0]]);
      befriend(a, b);
      befriend(b, c);
      startAll([a, b, c], limits: const ConnectionLimits(places: 1));
      // B's one place is busy with C.
      c.discover(b);
      async.elapse(const Duration(seconds: 1));
      final busy = c.connections.single;
      a.discover(b);
      for (var i = 0; i < 10; i++) {
        busy.send([1]);
        async.elapse(const Duration(seconds: 1));
      }
      expect(a.manager.calling, 0);
      expect(a.lines.length, lessThanOrEqualTo(3));
      expect(b.manager.places, 1);
    });
  });

  test('closing during a knock leaves no timers', () {
    fakeAsync((async) {
      final a = device('10.0.0.1');
      final s = device('10.0.0.2');
      a.welcome(s);
      startAll([a, s], latency: const Duration(milliseconds: 100));
      a.discover(s);
      async.elapse(const Duration(milliseconds: 50));
      a.manager.close();
      s.manager.close();
      async.elapse(const Duration(seconds: 20));
      expect(async.pendingTimers, isEmpty);
    });
  });

  test('an app that fails to list members ends the round quietly', () {
    fakeAsync((async) {
      final a = device('10.0.0.1');
      final b = device('10.0.0.2');
      befriend(a, b);
      a.policy.listFails = true;
      startAll([a, b]);
      a.discover(b);
      async.elapse(const Duration(seconds: 1));
      expect(a.manager.places, 0);
      expect(a.manager.calling, 0);
    });
  });

  test('closing leaves no timers', () {
    fakeAsync((async) {
      final a = device('10.0.0.1', count: 3);
      final b = device('10.0.0.2', only: [ensembles[0]]);
      befriend(a, b);
      absentMembers(a, ensembles[1], 3);
      startAll([a, b]);
      a.discover(b);
      async.elapse(const Duration(seconds: 1));
      b.connections.single.close();
      async.flushMicrotasks();
      expect(a.manager.misses, greaterThan(0));
      expect(a.manager.heldBack, 1);
      a.manager.close();
      b.manager.close();
      async.flushMicrotasks();
      expect(async.pendingTimers, isEmpty);
    });
  });
}
