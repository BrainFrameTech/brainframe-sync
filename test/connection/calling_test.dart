// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

@Timeout(Duration(minutes: 3))
library;

import 'dart:io';

import 'package:brainframe_sync/src/connection/connection_key.dart';
import 'package:brainframe_sync/src/connection/connection_manager.dart';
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
    expect(limits.unsentMessages, 4);
    expect(limits.appQuestions, 16);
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
        // Onto a network without B.
        a.lose(b);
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
      // A chooses in every ensemble, whatever keys came: one that doesn't
      // leaves out members whose own calls are on their way.
      for (var i = 0; i < 6; i++) {
        final (mine, theirs) = (
          a.keys[ensembles[i]]!,
          others[i].keys[ensembles[i]]!,
        );
        if (mine.publicKey.compareTo(theirs.publicKey) > 0) {
          a.keys[ensembles[i]] = theirs;
          others[i].keys[ensembles[i]] = mine;
        }
      }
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

  test('rounds for devices discovery forgets stop, and call nobody', () {
    fakeAsync((async) {
      // Fifty devices that answer nobody are announced at once, faster than
      // calls end, with room to remember 4 and make 1 call at a time.
      final a = device('10.0.0.1');
      final others = [for (var i = 0; i < 50; i++) device('10.0.1.$i')];
      absentMembers(a, ensembles[0], 1);
      startAll(
        [a, ...others],
        limits: const ConnectionLimits(
          addressesRemembered: 4,
          callsInProgress: 1,
        ),
        latency: const Duration(seconds: 1),
      );
      for (final other in others) {
        a.discover(other);
        async.elapse(const Duration(milliseconds: 10));
        expect(a.manager.waitingToCall, lessThanOrEqualTo(4));
      }
      final dialled = a.dialled.length;
      async.elapse(const Duration(minutes: 2));
      // After the first call, only the 4 still known are called.
      expect(a.dialled.skip(dialled).toSet(), {
        for (var i = 46; i < 50; i++) '10.0.1.$i',
      });
    });
  });

  test('rounds still waiting on the app are bounded', () {
    fakeAsync((async) {
      final a = device('10.0.0.1');
      final others = [for (var i = 0; i < 50; i++) device('10.0.1.$i')];
      a.policy.listStalls = true;
      startAll([
        a,
        ...others,
      ], limits: const ConnectionLimits(addressesRemembered: 4));
      for (final other in others) {
        a.discover(other);
        async.elapse(const Duration(milliseconds: 10));
      }
      expect(a.policy.listings, 8, reason: 'twice the devices remembered');

      // The app gets 10 seconds to list them. Then the rounds end, and the
      // devices still known get theirs.
      async.elapse(const Duration(seconds: 10));
      expect(a.policy.listings, 12);
    });
  });

  test('a device lost is called no more, even in the middle of a round', () {
    fakeAsync((async) {
      final a = device('10.0.0.1');
      final s = device('10.0.0.2');
      absentMembers(a, ensembles[0], 80);
      startAll([a, s], latency: const Duration(seconds: 1));
      a.discover(s);
      async.elapse(const Duration(seconds: 3));
      final knocks = a.dialled.length;
      expect(knocks, inInclusiveRange(1, 3), reason: '10 knocks to make');
      a.manager.discovered(
        CandidateLost(
          Candidate(
            name: s.name,
            address: InternetAddress(s.address),
            port: s.port,
          ),
        ),
      );
      async.elapse(const Duration(minutes: 2));
      expect(a.dialled, hasLength(knocks));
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

  group('two devices that each announce several addresses, and find each '
      'other at all of them, keep one connection', () {
    for (final lowerFirst in [true, false]) {
      for (final addresses in [2, 3]) {
        for (final gap in [0, 10, 40]) {
          for (final apart in [0, 5, 30]) {
            final who = lowerFirst ? 'lower' : 'higher';
            test('$addresses addresses, the $who key first, the other $gap ms '
                'later, addresses $apart ms apart', () {
              fakeAsync((async) {
                var a = device('10.0.0.1');
                var b = device('10.0.0.2');
                final aLower =
                    a.keys[ensembles[0]]!.publicKey.compareTo(
                      b.keys[ensembles[0]]!.publicKey,
                    ) <
                    0;
                if (aLower != lowerFirst) (a, b) = (b, a);
                befriend(a, b);
                // Each is reachable at its own address, and at bridges'.
                String alias(Device d, int i) =>
                    i == 0 ? d.address : '172.${16 + i}.0.${d.address[7]}';
                final network = {
                  for (final d in [a, b])
                    for (var i = 0; i < addresses; i++)
                      (alias(d, i), d.port): d,
                };
                for (final d in [a, b]) {
                  d.start(network, latency: const Duration(milliseconds: 5));
                }
                void discoverAll(Device at, Device other) {
                  for (var i = 0; i < addresses; i++) {
                    at.manager.discovered(
                      CandidateFound(
                        Candidate(
                          name: other.name,
                          address: InternetAddress(alias(other, i)),
                          port: other.port,
                        ),
                      ),
                    );
                    async.elapse(Duration(milliseconds: apart));
                  }
                }

                discoverAll(a, b);
                async.elapse(Duration(milliseconds: gap));
                discoverAll(b, a);
                async.elapse(const Duration(seconds: 15));
                for (final (x, y) in [(a, b), (b, a)]) {
                  final open = x.openTo(y, ensembles[0]).toList();
                  expect(open, hasLength(1));
                  expect(open.single.isReady, isTrue);
                }
                a.manager.close();
                b.manager.close();
                async.flushMicrotasks();
              });
            });
          }
        }
      }
    }
  });

  test('a forged announcement under a device\'s name doesn\'t hold it up', () {
    for (final lower in [true, false]) {
      fakeAsync((async) {
        var a = device('10.0.0.1');
        var b = device('10.0.0.2');
        final aLower =
            a.keys[ensembles[0]]!.publicKey.compareTo(
              b.keys[ensembles[0]]!.publicKey,
            ) <
            0;
        if (aLower != lower) (a, b) = (b, a);
        befriend(a, b);
        // Silent forgeries under B's name, announced before B.
        final forged = [
          for (var i = 0; i < 4; i++) device('10.0.9.$i')..silent = true,
        ];
        startAll([a, b, ...forged]);
        for (final f in forged) {
          a.manager.discovered(
            CandidateFound(
              Candidate(
                name: b.name,
                address: InternetAddress(f.address),
                port: f.port,
              ),
            ),
          );
        }
        a.discover(b);
        b.discover(a);
        async.elapse(const Duration(seconds: 1));
        expect(a.openTo(b, ensembles[0]), hasLength(1), reason: 'lower $lower');
        a.manager.close();
        b.manager.close();
        async.flushMicrotasks();
      });
    }
  });

  test('two rounds that read the members slowly still make one call of our '
      'own at a time', () {
    fakeAsync((async) {
      var a = device('10.0.0.1');
      var b = device('10.0.0.2');
      if (a.keys[ensembles[0]]!.publicKey.compareTo(
            b.keys[ensembles[0]]!.publicKey,
          ) <
          0) {
        (a, b) = (b, a);
      }
      // A has the higher key, so B chooses. A lists B, then a member on no
      // device here, 10 ms apart, so each round has read B before either
      // knocks.
      befriend(a, b);
      absentMembers(a, ensembles[0], 1);
      a.policy.listDelay = const Duration(milliseconds: 10);
      final network = {
        (b.address, b.port): b,
        ('172.17.0.2', b.port): b,
        (a.address, a.port): a,
      };
      a.start(network);
      b.start(network);
      a.dialTime = const Duration(milliseconds: 100);
      for (final address in [b.address, '172.17.0.2']) {
        a.manager.discovered(
          CandidateFound(
            Candidate(
              name: b.name,
              address: InternetAddress(address),
              port: b.port,
            ),
          ),
        );
      }
      async.elapse(const Duration(seconds: 2));
      // One call reached B, asked about at the knock and again once proved.
      expect(b.policy.askedAbout(a.keys[ensembles[0]]!.publicKey), 2);
      expect(a.openTo(b, ensembles[0]), hasLength(1));
      a.manager.close();
      b.manager.close();
      async.flushMicrotasks();
    });
  });

  test('a device found at two addresses is called at the second once the '
      'first fails', () {
    for (final lower in [true, false]) {
      fakeAsync((async) {
        var a = device('10.0.0.1');
        var b = device('10.0.0.2');
        final aLower =
            a.keys[ensembles[0]]!.publicKey.compareTo(
              b.keys[ensembles[0]]!.publicKey,
            ) <
            0;
        if (aLower != lower) (a, b) = (b, a);
        befriend(a, b);
        startAll([a, b]);
        a.dialled.clear();
        // Opening a line takes a while, so the second round starts while the
        // first call is still under way.
        a.dialTime = const Duration(milliseconds: 100);
        // Nobody listens at the first address.
        for (final address in ['10.9.9.9', b.address]) {
          a.manager.discovered(
            CandidateFound(
              Candidate(
                name: b.name,
                address: InternetAddress(address),
                port: b.port,
              ),
            ),
          );
        }
        async.elapse(const Duration(seconds: 1));
        expect(a.dialled, ['10.9.9.9', b.address], reason: 'lower $lower');
        expect(a.manager.places, 1, reason: 'lower $lower');
        a.manager.close();
        b.manager.close();
        async.flushMicrotasks();
      });
    }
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

  test('a line opened after the network changed carries no knock', () {
    fakeAsync((async) {
      final a = device('10.0.0.1')..dialTime = const Duration(seconds: 1);
      final b = device('10.0.0.2');
      befriend(a, b);
      startAll([a, b]);
      a.discover(b);
      async.elapse(const Duration(milliseconds: 500));
      a.lose(b);
      a.manager.networkChanged();
      async.elapse(const Duration(seconds: 20));
      expect(a.lines.single.destroyed, isTrue);
      expect(b.policy.questions, 0);
    });
  });

  test('a call proved before the network changed is refused once the app '
      'answers', () {
    fakeAsync((async) {
      final a = device('10.0.0.1');
      final b = device('10.0.0.2');
      befriend(a, b);
      a.policy.holdsSecond = true;
      // A's first question about B is when taking the call; make it the
      // second.
      a.policy.standingOf(ensembles[0], b.keys[ensembles[0]]!.publicKey);
      startAll([a, b]);
      a.discover(b);
      async.elapse(const Duration(milliseconds: 100));
      expect(a.manager.beingChecked, 1);
      a.lose(b);
      a.manager.networkChanged();
      a.policy.releaseHeld();
      async.flushMicrotasks();
      expect(a.manager.places, 0);
      expect(a.lines.single.destroyed, isTrue);
    });
  });

  test('a call being taken when membership changes is refused', () {
    fakeAsync((async) {
      final a = device('10.0.0.1');
      final b = device('10.0.0.2');
      befriend(a, b);
      b.policy.holdsSecond = true;
      startAll([a, b]);
      a.call(b);
      async.elapse(const Duration(milliseconds: 100));
      expect(b.manager.beingChecked, 1);
      // B's app removes A, but its answer, already decided, says member.
      b.policy.standings.clear();
      b.manager.membershipChanged(ensembles[0]);
      b.policy.releaseHeld();
      async.flushMicrotasks();
      expect(b.manager.places, 0);
      expect(a.lines.single.destroyed, isTrue);
    });
  });

  test('calls waiting for a turn are bounded, direct calls too', () {
    fakeAsync((async) {
      final a = device('10.0.0.1');
      final s = device('10.0.0.2');
      a.welcome(s);
      startAll(
        [a, s],
        limits: const ConnectionLimits(
          callsInProgress: 1,
          addressesRemembered: 2,
        ),
        latency: const Duration(seconds: 1),
      );
      final outcomes = <CallOutcome>[];
      for (var i = 0; i < 10; i++) {
        a.call(s).then(outcomes.add);
      }
      async.flushMicrotasks();
      expect(a.manager.waitingToCall, 4);
      expect(outcomes, List.filled(5, CallOutcome.busy));
      a.manager.close();
      s.manager.close();
      async.flushMicrotasks();
    });
  });

  test('a paused round is forgotten with its device', () {
    fakeAsync((async) {
      final a = device('10.0.0.1');
      final others = [for (var i = 0; i < 10; i++) device('10.0.1.$i')];
      absentMembers(a, ensembles[0], 16);
      startAll(
        [a, ...others],
        limits: const ConnectionLimits(failedKnocks: 1, addressesRemembered: 2),
      );
      for (final other in others) {
        a.discover(other);
        async.flushMicrotasks();
        expect(a.manager.pausedRounds, lessThanOrEqualTo(2));
      }
      expect(a.manager.pausedRounds, greaterThan(0));
      final last = others.last;
      a.manager.discovered(
        CandidateLost(
          Candidate(
            name: last.name,
            address: InternetAddress(last.address),
            port: last.port,
          ),
        ),
      );
      expect(a.manager.pausedRounds, lessThanOrEqualTo(1));
    });
  });

  test('one member the app stalls on holds up no removal', () {
    fakeAsync((async) {
      final b = device('10.0.0.2');
      final callers = [for (var i = 0; i < 3; i++) device('10.0.1.$i')];
      for (final caller in callers) {
        befriend(caller, b);
      }
      startAll([b, ...callers]);
      for (final caller in callers) {
        caller.call(b);
      }
      async.elapse(const Duration(seconds: 1));
      expect(b.manager.places, 3);
      // The app stalls on the first, and has removed the last.
      final keys = [for (final c in callers) c.keys[ensembles[0]]!.publicKey];
      b.policy.stalls.add(keys.first);
      b.policy.standings.remove((ensembles[0], keys.last));
      b.manager.membershipChanged(ensembles[0]);
      async.flushMicrotasks();
      expect(b.openTo(callers.last, ensembles[0]), isEmpty);
      expect(b.openTo(callers[1], ensembles[0]), hasLength(1));
      expect(b.openTo(callers.first, ensembles[0]), hasLength(1));
      // Unconfirmed after 10 seconds, it is closed too.
      async.elapse(const Duration(seconds: 10));
      expect(b.openTo(callers.first, ensembles[0]), isEmpty);
      expect(b.openTo(callers[1], ensembles[0]), hasLength(1));
    });
  });

  test('an app that throws at once is reported, and costs no question', () {
    fakeAsync((async) {
      final b = device('10.0.0.2');
      final callers = [for (var i = 0; i < 20; i++) device('10.0.1.$i')];
      for (final caller in callers) {
        befriend(caller, b);
      }
      b.policy.throwsSecond = true;
      startAll([b, ...callers]);
      for (final caller in callers.take(19)) {
        caller.call(b);
        async.elapse(const Duration(milliseconds: 100));
      }
      expect(b.appErrors, hasLength(19));
      expect(b.manager.places, 0);
      // The 20th is let in: no answer is still counted as awaited.
      b.policy.throwsSecond = false;
      callers.last.call(b);
      async.elapse(const Duration(milliseconds: 100));
      expect(b.manager.places, 1);
    });
  });

  test('a round kept from a turn by a full queue runs once one frees', () {
    fakeAsync((async) {
      final a = device('10.0.0.1');
      final s = device('10.0.0.2');
      final b = device('10.0.0.3');
      a.welcome(s);
      befriend(a, b);
      startAll(
        [a, s, b],
        limits: const ConnectionLimits(
          callsInProgress: 1,
          addressesRemembered: 2,
        ),
        latency: const Duration(seconds: 1),
      );
      // Direct calls fill the turn and the queue.
      for (var i = 0; i < 5; i++) {
        a.call(s);
      }
      async.flushMicrotasks();
      a.discover(b);
      async.elapse(const Duration(seconds: 1));
      expect(a.manager.places, 0);
      // It runs once the 30 seconds since it started are over.
      async.elapse(const Duration(seconds: 60));
      expect(a.manager.places, 1);
    });
  });

  test('a device lost while waiting for a round lets the next one in', () {
    fakeAsync((async) {
      final a = device('10.0.0.1');
      final others = [for (var i = 0; i < 6; i++) device('10.0.1.$i')];
      a.policy.listStalls = true;
      startAll([
        a,
        ...others,
      ], limits: const ConnectionLimits(addressesRemembered: 2));
      // Four rounds stall, a second apart; the last two devices wait.
      for (final other in others) {
        a.discover(other);
        async.elapse(const Duration(seconds: 1));
      }
      expect(a.policy.listings, 4);
      final lost = others[4];
      a.manager.discovered(
        CandidateLost(
          Candidate(
            name: lost.name,
            address: InternetAddress(lost.address),
            port: lost.port,
          ),
        ),
      );
      // The first stalled round ends 10 seconds in, and lets in the last.
      async.elapse(const Duration(seconds: 4, milliseconds: 500));
      expect(a.policy.listings, 5);
    });
  });

  test('rounds end without waiting for the app to finish cancelling', () {
    fakeAsync((async) {
      final a = device('10.0.0.1');
      final others = [for (var i = 0; i < 40; i++) device('10.0.1.$i')];
      absentMembers(a, ensembles[0], 1);
      a.policy.listHangs = true;
      startAll([
        a,
        ...others,
      ], limits: const ConnectionLimits(addressesRemembered: 2));
      for (final other in others) {
        a.discover(other);
        async.elapse(const Duration(seconds: 11));
        expect(a.manager.rounds, lessThanOrEqualTo(1));
      }
      // Cancels that never finish stop new listings at 16.
      expect(a.policy.listings, 16);
    });
  });

  test('a round stopped mid-listing ends without waiting for the app', () {
    fakeAsync((async) {
      final a = device('10.0.0.1');
      final s = device('10.0.0.2');
      // A full knock's worth, given at once; then the listing hangs.
      absentMembers(a, ensembles[0], 8);
      a.policy.listHangs = true;
      startAll([a, s], latency: const Duration(seconds: 1));
      a.discover(s);
      async.elapse(const Duration(milliseconds: 500));
      expect(a.manager.calling, 1);
      a.manager.discovered(
        CandidateLost(
          Candidate(
            name: s.name,
            address: InternetAddress(s.address),
            port: s.port,
          ),
        ),
      );
      async.elapse(const Duration(seconds: 5));
      expect(a.manager.rounds, 0);
    });
  });

  test('closing lets go of proved calls waiting for the app', () {
    fakeAsync((async) {
      final b = device('10.0.0.2');
      final callers = [for (var i = 0; i < 3; i++) device('10.0.1.$i')];
      for (final caller in callers) {
        befriend(caller, b);
      }
      b.policy.stallsSecond = true;
      startAll([b, ...callers]);
      for (final caller in callers) {
        caller.call(b);
      }
      async.elapse(const Duration(milliseconds: 100));
      expect(b.manager.beingChecked, 3);
      b.manager.close();
      async.flushMicrotasks();
      expect(b.manager.beingChecked, 0);
      expect(callers.map((c) => c.lines.single.destroyed), everyElement(true));
    });
  });

  test('an app that fails to list its engrams stops no later round', () {
    fakeAsync((async) {
      final a = device('10.0.0.1');
      final b = device('10.0.0.2');
      befriend(a, b);
      startAll([a, b]);
      a.failEngrams = StateError('no engrams');
      a.discover(b);
      async.elapse(const Duration(seconds: 1));
      expect(a.appErrors, isNotEmpty);
      expect(a.manager.places, 0);
      a.failEngrams = null;
      a.manager.wantsToSend(ensembles[0]);
      async.elapse(const Duration(seconds: 1));
      expect(a.manager.places, 1);
    });
  });

  group('a change of membership, with 20 connections', () {
    late Device a;

    void connectTwenty(FakeAsync async) {
      a = device('10.0.0.1');
      final others = [for (var i = 2; i < 22; i++) device('10.0.0.$i')];
      for (final other in others) {
        befriend(a, other);
      }
      startAll([a, ...others]);
      for (final other in others) {
        a.discover(other);
      }
      // However the keys fall: see "no more than 4 calls".
      for (var i = 0; i < 90 && a.manager.places < 20; i++) {
        async.elapse(const Duration(minutes: 1));
      }
      expect(a.manager.places, 20);
    }

    test('keeps them all, asking 16 at a time', () {
      fakeAsync((async) {
        connectTwenty(async);
        final before = a.policy.questions;
        a.policy.holdsSecond = true;
        a.manager.membershipChanged(ensembles[0]);
        async.flushMicrotasks();
        expect(a.policy.questions - before, 16);
        // Each answer lets another be asked.
        a.policy.releaseHeld();
        async.flushMicrotasks();
        expect(a.policy.questions - before, 20);
        a.policy.releaseHeld();
        async.elapse(const Duration(seconds: 1));
        expect(a.manager.places, 20);
      });
    });

    test('closes those still waiting their turn after 10 seconds', () {
      fakeAsync((async) {
        connectTwenty(async);
        a.policy.stallsSecond = true;
        a.manager.membershipChanged(ensembles[0]);
        async.elapse(const Duration(seconds: 9));
        expect(a.manager.places, 20);
        async.elapse(const Duration(seconds: 2));
        // The 16 asked got no answer, and the 4 no turn.
        expect(a.manager.places, 0);
      });
    });
  });

  test('after a change of network, devices found are called again', () {
    fakeAsync((async) {
      final a = device('10.0.0.1');
      final b = device('10.0.0.2');
      befriend(a, b);
      startAll([a, b]);
      a.discover(b);
      async.elapse(const Duration(seconds: 1));
      expect(a.manager.places, 1);
      // Both woke from sleep, say: each end's connection is gone.
      for (final line in a.lines) {
        line.destroy();
      }
      async.elapse(const Duration(seconds: 1));
      expect(a.manager.places, 0);
      a.manager.networkChanged();
      b.manager.networkChanged();
      // Discovery, seeing the same devices, reports nothing new.
      async.elapse(const Duration(seconds: 5));
      expect(a.manager.places, 1);
    });
  });

  test('a call under way when the network changes is dropped', () {
    fakeAsync((async) {
      final a = device('10.0.0.1');
      final b = device('10.0.0.2');
      befriend(a, b);
      startAll([a, b], latency: const Duration(milliseconds: 100));
      a.discover(b);
      async.elapse(const Duration(milliseconds: 150));
      a.lose(b);
      a.manager.networkChanged();
      async.elapse(const Duration(seconds: 20));
      expect(a.manager.places, 0);
      expect(a.lines.single.destroyed, isTrue);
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

  test('proved calls wait for the app at most 10 seconds, 16 at a time', () {
    fakeAsync((async) {
      final b = device('10.0.0.2');
      final callers = [for (var i = 0; i < 20; i++) device('10.0.1.$i')];
      for (final caller in callers) {
        befriend(caller, b);
      }
      b.policy.stallsSecond = true;
      startAll([b, ...callers]);
      for (final caller in callers) {
        caller.call(b);
        async.elapse(const Duration(milliseconds: 100));
      }
      expect(b.manager.beingChecked, 16);
      expect(callers.where((c) => c.lines.single.destroyed), hasLength(4));
      async.elapse(const Duration(seconds: 10));
      expect(b.manager.beingChecked, 0);
      expect(b.manager.places, 0);

      // The app still owes those answers, so the next calls are refused at
      // once.
      final more = [for (var i = 0; i < 5; i++) device('10.0.2.$i')];
      for (final caller in more) {
        befriend(caller, b);
        caller.start({
          for (final d in [b, ...more]) (d.address, d.port): d,
        });
        caller.call(b);
      }
      async.elapse(const Duration(milliseconds: 100));
      expect(b.manager.beingChecked, 0);
      expect(more.map((c) => c.lines.single.destroyed), everyElement(true));
      for (final caller in more) {
        caller.manager.close();
      }
      b.manager.close();
      for (final caller in callers) {
        caller.manager.close();
      }
      async.flushMicrotasks();
      expect(async.pendingTimers, isEmpty);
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
