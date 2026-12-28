// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

@Timeout(Duration(minutes: 2))
library;

import 'dart:async';
import 'dart:io';

import 'package:brainframe_sync/src/connection/connection_key.dart';
import 'package:brainframe_sync/src/connection/ensemble_id.dart';
import 'package:brainframe_sync/src/connection/known_address.dart';
import 'package:brainframe_sync/src/connection/limits.dart';
import 'package:brainframe_sync/src/discovery/peer_discovery.dart';
import 'package:fake_async/fake_async.dart';
import 'package:test/test.dart';

import 'devices.dart';

const learned = AddressSource.learned;
const person = AddressSource.enteredByPerson;
final one = EnsembleId([1]);

void main() {
  late List<ConnectionKeyPair> keys;
  var used = 0;

  setUpAll(() async {
    keys = [for (var i = 0; i < 8; i++) await ConnectionKeyPair.generate()];
  });
  setUp(() => used = 0);

  /// A in an engram with B, at [b]'s address. A reaches the devices in
  /// [others] too, and looks names up with [lookup].
  (Device, Device) twoDevices({
    String b = '10.0.0.2',
    bool hosted = false,
    Lookup? lookup,
    ConnectionLimits limits = const ConnectionLimits(),
    List<Device> others = const [],
    bool? aLower,
  }) {
    var (ka, kb) = (keys[used++], keys[used++]);
    if (aLower != null &&
        (ka.publicKey.compareTo(kb.publicKey) < 0) != aLower) {
      (ka, kb) = (kb, ka);
    }
    final da = Device('10.0.0.1', {one: ka});
    final db = Device(b, {one: kb});
    da.welcome(db);
    db.welcome(da);
    final network = {
      for (final d in [da, db, ...others]) (d.address, d.port): d,
    };
    da.start(network, hosted: hosted, lookup: lookup, limits: limits);
    db.start(network);
    return (da, db);
  }

  void end(FakeAsync async, List<Device> devices) {
    for (final d in devices) {
      d.manager.close();
    }
    async.flushMicrotasks();
  }

  /// Answers lookups from [names], and records each name asked.
  Lookup names(Map<String, List<String>> names, List<String> asked) =>
      (host) async {
        asked.add(host);
        final found = names[host];
        if (found == null) throw const SocketException('No such host.');
        return [for (final a in found) InternetAddress(a)];
      };

  /// Answers every lookup with an address nobody is at.
  Lookup everywhere(List<String> asked) {
    final given = <String, InternetAddress>{};
    return (host) async {
      asked.add(host);
      return [
        given.putIfAbsent(
          host,
          () => InternetAddress('10.0.9.${given.length}'),
        ),
      ];
    };
  }

  test('a known address is called for every engram, with no discovery', () {
    fakeAsync((async) {
      final (a, b) = twoDevices();
      a.manager.addKnownAddress(b.address, b.port, source: learned);
      async.elapse(const Duration(seconds: 1));
      expect(a.openTo(b, one), hasLength(1));
      end(async, [a, b]);
    });
  });

  test('a name is looked up, and called at the address it gives', () {
    fakeAsync((async) {
      final asked = <String>[];
      final (a, b) = twoDevices(
        lookup: names({
          'peer.example': ['10.0.0.2'],
        }, asked),
      );
      a.manager.addKnownAddress(' Peer.Example ', b.port, source: learned);
      async.elapse(const Duration(seconds: 1));
      expect(asked, ['peer.example']);
      expect(a.dialled, ['10.0.0.2']);
      expect(a.openTo(b, one), hasLength(1));
      end(async, [a, b]);
    });
  });

  test('a hosted peer calls a learned name only at its public addresses', () {
    fakeAsync((async) {
      final asked = <String>[];
      final (a, b) = twoDevices(
        b: '8.8.8.8',
        hosted: true,
        lookup: names({
          'peer.example': [
            '127.0.0.1',
            '169.254.169.254',
            '10.0.0.2',
            '::ffff:10.0.0.2',
            '8.8.8.8',
          ],
        }, asked),
      );
      a.manager.addKnownAddress('peer.example', b.port, source: learned);
      async.elapse(const Duration(seconds: 1));
      expect(a.dialled, ['8.8.8.8']);
      expect(a.openTo(b, one), hasLength(1));
      end(async, [a, b]);
    });
  });

  test('a hosted peer calls a name a person entered at any address', () {
    fakeAsync((async) {
      final asked = <String>[];
      final (a, b) = twoDevices(
        hosted: true,
        lookup: names({
          'nas.local': ['10.0.0.2'],
        }, asked),
      );
      a.manager.addKnownAddress('nas.local', b.port, source: person);
      async.elapse(const Duration(seconds: 1));
      expect(a.openTo(b, one), hasLength(1));
      end(async, [a, b]);
    });
  });

  test('a hosted peer refuses a learned address that is not public', () {
    fakeAsync((async) {
      final (a, b) = twoDevices(hosted: true);
      for (final address in [
        '10.0.0.2',
        '169.254.169.254',
        '127.0.0.1',
        '::1',
        '::ffff:127.0.0.1',
        '64:ff9b::a00:2',
      ]) {
        expect(
          a.manager.addKnownAddress(address, 1, source: learned),
          isFalse,
          reason: address,
        );
      }
      async.elapse(const Duration(seconds: 1));
      expect(a.dialled, isEmpty);
      // Entered by a person, it is called.
      expect(
        a.manager.addKnownAddress(b.address, b.port, source: person),
        isTrue,
      );
      async.elapse(const Duration(seconds: 1));
      expect(a.openTo(b, one), hasLength(1));
      end(async, [a, b]);
    });
  });

  test('a peer that is not hosted calls a learned private address', () {
    fakeAsync((async) {
      final (a, b) = twoDevices();
      a.manager.addKnownAddress(b.address, b.port, source: learned);
      async.elapse(const Duration(seconds: 1));
      expect(a.openTo(b, one), hasLength(1));
      end(async, [a, b]);
    });
  });

  test('hosts and ports that cannot be called are refused', () {
    fakeAsync((async) {
      final (a, b) = twoDevices();
      for (final (host, port) in [
        ('', 1),
        ('   ', 1),
        ('a' * (maxHostLength + 1), 1),
        ('peer.example', 0),
        ('peer.example', 65536),
      ]) {
        expect(
          () => a.manager.addKnownAddress(host, port, source: person),
          throwsArgumentError,
          reason: '$host:$port',
        );
      }
      end(async, [a, b]);
    });
  });

  test('a name that later gives a private address is never called there', () {
    fakeAsync((async) {
      final asked = <String>[];
      final answers = {
        'peer.example': ['8.8.8.8'],
      };
      final (a, b) = twoDevices(
        b: '8.8.8.8',
        hosted: true,
        lookup: names(answers, asked),
      );
      a.manager.addKnownAddress('peer.example', b.port, source: learned);
      async.elapse(const Duration(seconds: 1));
      expect(a.openTo(b, one), hasLength(1));
      // It now points inside the data center.
      answers['peer.example'] = ['127.0.0.1', '10.0.0.1'];
      b.manager.close();
      async.elapse(const Duration(minutes: 10));
      a.manager.wantsToSend(one);
      async.elapse(const Duration(seconds: 1));
      expect(asked.length, greaterThan(1));
      expect(a.dialled.toSet(), {'8.8.8.8'});
      end(async, [a]);
    });
  });

  test('a name that moves is called where it went', () {
    fakeAsync((async) {
      final asked = <String>[];
      final answers = {
        'peer.example': ['10.0.0.9'],
      };
      final (a, b) = twoDevices(lookup: names(answers, asked));
      a.manager.addKnownAddress('peer.example', b.port, source: learned);
      async.elapse(const Duration(seconds: 1));
      expect(a.dialled, ['10.0.0.9']);
      answers['peer.example'] = ['10.0.0.2'];
      async.elapse(const Duration(seconds: 31));
      a.manager.wantsToSend(one);
      async.elapse(const Duration(seconds: 1));
      expect(a.openTo(b, one), hasLength(1));
      end(async, [a, b]);
    });
  });

  test('a name that cannot be looked up is tried again later', () {
    fakeAsync((async) {
      final asked = <String>[];
      final answers = <String, List<String>>{};
      final (a, b) = twoDevices(lookup: names(answers, asked));
      a.manager.addKnownAddress('peer.example', b.port, source: learned);
      async.elapse(const Duration(seconds: 1));
      expect(asked, hasLength(1));
      expect(a.dialled, isEmpty);
      answers['peer.example'] = ['10.0.0.2'];
      async.elapse(const Duration(seconds: 31));
      a.manager.wantsToSend(one);
      async.elapse(const Duration(seconds: 1));
      expect(a.openTo(b, one), hasLength(1));
      end(async, [a, b]);
    });
  });

  test('a name is looked up at most once in 30 seconds', () {
    fakeAsync((async) {
      final asked = <String>[];
      final (a, b) = twoDevices(
        lookup: names({
          'peer.example': ['10.0.0.9'],
        }, asked),
      );
      a.manager.addKnownAddress('peer.example', b.port, source: learned);
      for (var i = 0; i < 20; i++) {
        a.manager.wantsToSend(one);
        a.manager.addKnownAddress('peer.example', b.port, source: learned);
        async.elapse(const Duration(seconds: 1));
      }
      expect(asked, hasLength(1));
      async.elapse(const Duration(seconds: 11));
      a.manager.wantsToSend(one);
      async.elapse(const Duration(seconds: 1));
      expect(asked, hasLength(2));
      end(async, [a, b]);
    });
  });

  test('every known address is looked up again each hour', () {
    fakeAsync((async) {
      final asked = <String>[];
      final (a, b) = twoDevices(
        lookup: names({
          'peer.example': ['10.0.0.9'],
        }, asked),
      );
      a.manager.addKnownAddress('peer.example', b.port, source: learned);
      async.elapse(const Duration(hours: 3, seconds: 1));
      expect(asked, hasLength(4));
      end(async, [a, b]);
    });
  });

  test('a name is called at no more than 4 of its addresses', () {
    fakeAsync((async) {
      final asked = <String>[];
      final (a, b) = twoDevices(
        lookup: names({
          'peer.example': [
            '10.0.0.9',
            '10.0.0.9',
            for (var i = 10; i < 30; i++) '10.0.0.$i',
          ],
        }, asked),
      );
      a.manager.addKnownAddress('peer.example', b.port, source: learned);
      async.elapse(const Duration(seconds: 1));
      expect(a.dialled, ['10.0.0.9', '10.0.0.10', '10.0.0.11', '10.0.0.12']);
      end(async, [a, b]);
    });
  });

  test('a lookup that never ends runs out of time, and at most 4 run at once, '
      'even out of time', () {
    fakeAsync((async) {
      final pending = <String, Completer<List<InternetAddress>>>{};
      final (a, b) = twoDevices(
        lookup: (host) => (pending[host] = Completer()).future,
      );
      for (var i = 0; i < 6; i++) {
        a.manager.addKnownAddress('peer$i.example', b.port, source: learned);
      }
      async.elapse(const Duration(seconds: 1));
      expect(pending.keys, [for (var i = 0; i < 4; i++) 'peer$i.example']);
      async.elapse(const Duration(minutes: 5));
      expect(pending, hasLength(4));
      // One ends at last, long after its time ran out: its answer is not
      // used, and the next lookup starts.
      pending['peer0.example']!.complete([InternetAddress('10.0.0.2')]);
      async.elapse(const Duration(seconds: 1));
      expect(pending, hasLength(5));
      expect(a.dialled, isEmpty);
      end(async, [a, b]);
    });
  });

  test('discovery never makes a peer look anything up, nor does an address '
      'given', () {
    fakeAsync((async) {
      final asked = <String>[];
      final (a, b) = twoDevices(lookup: names({}, asked));
      a.manager.discovered(
        CandidateFound(
          Candidate(
            name: 'peer.example',
            address: InternetAddress('10.0.0.9'),
            port: 1,
          ),
        ),
      );
      a.discover(b);
      a.manager.addKnownAddress('10.0.0.2', b.port, source: learned);
      async.elapse(const Duration(hours: 2));
      a.manager.networkChanged();
      async.elapse(const Duration(seconds: 1));
      expect(asked, isEmpty);
      end(async, [a, b]);
    });
  });

  test('known addresses outlast a network change and forged announcements', () {
    fakeAsync((async) {
      final (a, b) = twoDevices(
        limits: const ConnectionLimits(addressesRemembered: 4),
      );
      b.listening = false;
      a.manager.addKnownAddress(b.address, b.port, source: learned);
      async.elapse(const Duration(seconds: 1));
      for (var i = 0; i < 300; i++) {
        a.manager.discovered(
          CandidateFound(
            Candidate(
              name: 'forged $i',
              address: InternetAddress('10.1.${i ~/ 250}.${i % 250}'),
              port: 1,
            ),
          ),
        );
      }
      b.listening = true;
      // Called again at once, with nothing else asked.
      a.manager.networkChanged();
      async.elapse(const Duration(seconds: 1));
      expect(a.openTo(b, one), hasLength(1));
      end(async, [a, b]);
    });
  });

  test('a lookup from before a network change is not used, and is done '
      'again', () {
    fakeAsync((async) {
      final pending = <Completer<List<InternetAddress>>>[];
      final (a, b) = twoDevices(
        lookup: (host) {
          final asked = Completer<List<InternetAddress>>();
          pending.add(asked);
          return asked.future;
        },
      );
      a.manager.addKnownAddress('peer.example', b.port, source: learned);
      async.flushMicrotasks();
      a.manager.networkChanged();
      pending.single.complete([InternetAddress('10.0.0.9')]);
      async.flushMicrotasks();
      expect(pending, hasLength(2));
      pending.last.complete([InternetAddress('10.0.0.2')]);
      async.elapse(const Duration(seconds: 1));
      expect(a.dialled, ['10.0.0.2']);
      end(async, [a, b]);
    });
  });

  test('a removed known address is called no more', () {
    fakeAsync((async) {
      final (a, b) = twoDevices();
      b.listening = false;
      a.manager.addKnownAddress(b.address, b.port, source: learned);
      async.elapse(const Duration(seconds: 1));
      expect(a.dialled, hasLength(1));
      a.manager.removeKnownAddress(' ${b.address}', b.port);
      a.manager.wantsToSend(one);
      async.elapse(const Duration(hours: 2));
      expect(a.dialled, hasLength(1));
      end(async, [a, b]);
    });
  });

  test('a removed known address stops its round', () {
    fakeAsync((async) {
      final (a, b) = twoDevices();
      a.dialTime = const Duration(seconds: 5);
      a.manager.addKnownAddress(b.address, b.port, source: learned);
      async.elapse(const Duration(seconds: 1));
      a.manager.removeKnownAddress(b.address, b.port);
      async.elapse(const Duration(seconds: 10));
      expect(a.manager.rounds, 0);
      expect(a.openTo(b, one), isEmpty);
      end(async, [a, b]);
    });
  });

  test('a known address asked for during the wait after a failed round is '
      'called once it is over', () {
    fakeAsync((async) {
      final (a, b) = twoDevices();
      b.listening = false;
      a.manager.addKnownAddress(b.address, b.port, source: learned);
      async.elapse(const Duration(seconds: 1));
      b.listening = true;
      a.manager.wantsToSend(one);
      async.elapse(const Duration(seconds: 5));
      expect(a.openTo(b, one), isEmpty);
      async.elapse(const Duration(seconds: 30));
      expect(a.openTo(b, one), hasLength(1));
      end(async, [a, b]);
    });
  });

  test('a name that moves is followed when its connection drops, with '
      'nothing asked', () {
    fakeAsync((async) {
      final asked = <String>[];
      final answers = {
        'peer.example': ['10.0.0.2'],
      };
      final c = Device('10.0.0.3', {one: keys[used + 2]});
      final (a, b) = twoDevices(lookup: names(answers, asked), others: [c]);
      // Another member of the engram, where the name now points.
      c.welcome(a);
      a.welcome(c);
      c.start({(a.address, a.port): a, (c.address, c.port): c});
      a.manager.addKnownAddress('peer.example', b.port, source: learned);
      async.elapse(const Duration(seconds: 1));
      expect(a.openTo(b, one), hasLength(1));
      answers['peer.example'] = ['10.0.0.3'];
      b.manager.close();
      async.elapse(const Duration(minutes: 6));
      expect(a.dialled, contains('10.0.0.3'));
      expect(a.openTo(c, one), hasLength(1));
      end(async, [a, b, c]);
    });
  });

  test('a name that cannot be looked up is tried again, ever more slowly, '
      'with nothing asked', () {
    fakeAsync((async) {
      final asked = <String>[];
      final at = <Duration>[];
      final (a, b) = twoDevices(
        lookup: (host) {
          at.add(async.elapsed);
          return names({}, asked)(host);
        },
      );
      a.manager.addKnownAddress('peer.example', b.port, source: learned);
      async.elapse(const Duration(minutes: 10));
      expect(at, [
        Duration.zero,
        const Duration(seconds: 30),
        const Duration(seconds: 90),
        const Duration(seconds: 210),
        const Duration(seconds: 450),
      ]);
      async.elapse(const Duration(hours: 5));
      // Then once an hour, and the hourly refresh adds no more.
      expect(at.length, lessThan(14));
      end(async, [a, b]);
    });
  });

  test('a learned address never pushes out one a person entered', () {
    fakeAsync((async) {
      final asked = <String>[];
      final (a, b) = twoDevices(
        lookup: everywhere(asked),
        limits: const ConnectionLimits(knownAddresses: 2),
      );
      expect(
        a.manager.addKnownAddress('p1.example', 1, source: person),
        isTrue,
      );
      expect(
        a.manager.addKnownAddress('p2.example', 1, source: person),
        isTrue,
      );
      for (var i = 0; i < 100; i++) {
        expect(
          a.manager.addKnownAddress('l$i.example', 1, source: learned),
          isFalse,
        );
      }
      async.elapse(const Duration(seconds: 31));
      asked.clear();
      a.manager.wantsToSend(one);
      async.flushMicrotasks();
      expect(asked, unorderedEquals(['p1.example', 'p2.example']));
      end(async, [a, b]);
    });
  });

  test('a network change in the middle of a round to a known address calls '
      'it again', () {
    fakeAsync((async) {
      final (a, b) = twoDevices();
      a.dialTime = const Duration(seconds: 2);
      b.listening = false;
      a.manager.addKnownAddress(b.address, b.port, source: learned);
      async.elapse(const Duration(seconds: 1));
      b.listening = true;
      a.manager.networkChanged();
      async.elapse(const Duration(seconds: 10));
      expect(a.openTo(b, one), hasLength(1));
      end(async, [a, b]);
    });
  });

  test('closing with a lookup in progress leaves no timers', () {
    fakeAsync((async) {
      final (a, b) = twoDevices(
        lookup: (host) => Completer<List<InternetAddress>>().future,
      );
      a.manager.addKnownAddress('peer.example', b.port, source: learned);
      async.elapse(const Duration(seconds: 1));
      end(async, [a, b]);
      expect(async.pendingTimers, isEmpty);
    });
  });

  test('two names at one address: removing one leaves the other called', () {
    fakeAsync((async) {
      final asked = <String>[];
      final (a, b) = twoDevices(
        lookup: names({
          'one.example': ['10.0.0.2'],
          'two.example': ['10.0.0.2'],
        }, asked),
      );
      a.dialTime = const Duration(seconds: 2);
      a.manager
        ..addKnownAddress('one.example', b.port, source: learned)
        ..addKnownAddress('two.example', b.port, source: learned);
      async.elapse(const Duration(seconds: 1));
      a.manager.removeKnownAddress('one.example', b.port);
      async.elapse(const Duration(seconds: 5));
      expect(a.openTo(b, one), hasLength(1));
      end(async, [a, b]);
    });
  });

  test('an address is kept in one spelling, so removed in any', () {
    fakeAsync((async) {
      final (a, b) = twoDevices();
      b.listening = false;
      a.manager.addKnownAddress('2001:DB8:0::1', b.port, source: learned);
      async.elapse(const Duration(seconds: 1));
      a.manager.removeKnownAddress('2001:db8::1', b.port);
      a.manager.wantsToSend(one);
      async.elapse(const Duration(hours: 2));
      expect(a.dialled, ['2001:db8::1']);
      end(async, [a, b]);
    });
  });

  test('a name is called at IPv4 and IPv6 addresses in turn', () {
    fakeAsync((async) {
      final asked = <String>[];
      final (a, b) = twoDevices(
        lookup: names({
          'peer.example': [
            for (var i = 1; i < 7; i++) 'fd00::$i',
            '10.0.0.9',
            '10.0.0.8',
          ],
        }, asked),
      );
      a.manager.addKnownAddress('peer.example', b.port, source: learned);
      async.elapse(const Duration(seconds: 1));
      expect(a.dialled, ['fd00::1', '10.0.0.9', 'fd00::2', '10.0.0.8']);
      end(async, [a, b]);
    });
  });

  test('rounds to many known addresses all run, past the devices discovery '
      'may report', () {
    fakeAsync((async) {
      final silent = [
        for (var i = 0; i < 8; i++)
          Device('10.0.1.$i', {one: keys[used + 2]})..silent = true,
      ];
      final (a, b) = twoDevices(
        limits: const ConnectionLimits(addressesRemembered: 1),
        others: silent,
        // B doesn't choose, so A may call it at every address at once.
        aLower: true,
      );
      for (final d in silent) {
        a.manager.addKnownAddress(d.address, d.port, source: learned);
      }
      // Four at once, each running out of time after 10 seconds.
      async.elapse(const Duration(seconds: 15));
      expect(a.dialled.toSet(), hasLength(8));
      end(async, [a, b]);
    });
  });

  test('at most so many known addresses are kept, the oldest learned one '
      'dropped first', () {
    fakeAsync((async) {
      final asked = <String>[];
      final (a, b) = twoDevices(
        lookup: everywhere(asked),
        limits: const ConnectionLimits(knownAddresses: 3),
      );
      a.manager
        ..addKnownAddress('p1.example', 1, source: person)
        ..addKnownAddress('l1.example', 1, source: learned)
        ..addKnownAddress('l2.example', 1, source: learned)
        ..addKnownAddress('l3.example', 1, source: learned);
      async.elapse(const Duration(seconds: 31));
      asked.clear();
      a.manager.wantsToSend(one);
      async.flushMicrotasks();
      expect(
        asked,
        unorderedEquals(['p1.example', 'l2.example', 'l3.example']),
      );
      // Entered by a person, a learned address is kept as though it were.
      a.manager
        ..addKnownAddress('l2.example', 1, source: person)
        ..addKnownAddress('p2.example', 1, source: person)
        ..addKnownAddress('p3.example', 1, source: person);
      async.elapse(const Duration(seconds: 31));
      asked.clear();
      a.manager.wantsToSend(one);
      async.flushMicrotasks();
      expect(
        asked,
        unorderedEquals(['l2.example', 'p2.example', 'p3.example']),
      );
      end(async, [a, b]);
    });
  });
}
