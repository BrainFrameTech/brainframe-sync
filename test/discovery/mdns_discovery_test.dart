// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:brainframe_sync/brainframe_sync.dart';
import 'package:brainframe_sync/src/discovery/dns_message.dart';
import 'package:brainframe_sync/src/discovery/mdns_discovery.dart'
    show isPrivateAddress;
import 'package:brainframe_sync/src/discovery/multicast_link.dart';
import 'package:fake_async/fake_async.dart';
import 'package:test/test.dart';

/// Carries packets between links in the same test.
class FakeNetwork {
  final links = <FakeLink>[];
  final sent = <Datagram>[];

  Future<MulticastLink> join(String address) async {
    final link = FakeLink(this, InternetAddress(address));
    links.add(link);
    return link;
  }

  void deliver(Uint8List bytes, String from, {int port = 5353}) {
    final packet = Datagram(bytes, InternetAddress(from), port);
    sent.add(packet);
    for (final link in links) {
      link._packets.add(packet);
    }
  }

  List<DnsMessage> get messages => [
    for (final packet in sent) DnsMessage.parse(packet.data),
  ];
}

class FakeLink implements MulticastLink {
  FakeLink(this.network, this.address);

  final FakeNetwork network;
  final InternetAddress address;
  final _packets = StreamController<Datagram>();
  final changed = Completer<void>();

  @override
  Stream<Datagram> get packets => _packets.stream;

  @override
  Future<void> get networkChanged => changed.future;

  @override
  void send(Uint8List Function(InternetAddress self) build) =>
      network.deliver(build(address), address.address);

  @override
  void close() {
    network.links.remove(this);
    unawaited(_packets.close());
  }
}

void main() {
  late FakeNetwork network;

  setUp(() => network = FakeNetwork());

  MdnsDiscovery device(String address, [List<DiscoveryEvent>? log]) {
    final discovery = MdnsDiscovery(openLink: () => network.join(address));
    if (log != null) discovery.events.listen(log.add);
    return discovery;
  }

  void run(FakeAsync async, Future<void> future) {
    unawaited(future);
    async.flushMicrotasks();
  }

  const service = MdnsDiscovery.serviceType;
  final name = 'ab' * 16;

  Uint8List announcement({
    String? as,
    int port = 7,
    int ttl = 120,
    String version = 'v=0',
  }) => DnsMessage.response([
    DnsRecord('${as ?? name}.$service', ttl, SrvData(port, 'h.local')),
    DnsRecord('${as ?? name}.$service', ttl, TxtData([version])),
    // A claimed address, pointing the reader at itself.
    DnsRecord('h.local', ttl, AddressData(Uint8List.fromList([127, 0, 0, 1]))),
  ]).toBytes();

  test('two devices find each other, and notice one leaving', () {
    fakeAsync((async) {
      final logA = <DiscoveryEvent>[];
      final logB = <DiscoveryEvent>[];
      final a = device('10.0.0.1', logA);
      final b = device('10.0.0.2', logB);
      run(async, a.start(port: 1000));
      run(async, b.start(port: 2000));
      async.elapse(const Duration(minutes: 10));

      final seenByA = (logA.single as CandidateFound).candidate;
      final seenByB = (logB.single as CandidateFound).candidate;
      expect((seenByA.address.address, seenByA.port), ('10.0.0.2', 2000));
      expect((seenByB.address.address, seenByB.port), ('10.0.0.1', 1000));

      run(async, b.stop());
      expect((logA.last as CandidateLost).candidate, seenByA);
      expect((logB.last as CandidateLost).candidate, seenByB);
      run(async, a.stop());
      expect(async.pendingTimers, isEmpty);
      expect(network.links, isEmpty);
    });
  });

  test('a device that vanishes without a goodbye is lost', () {
    fakeAsync((async) {
      final log = <DiscoveryEvent>[];
      run(async, device('10.0.0.1', log).start(port: 1));
      network.deliver(announcement(), '10.0.0.9');
      async.elapse(const Duration(seconds: 119));
      expect(log, hasLength(1));
      async.elapse(const Duration(seconds: 1));
      expect(log.last, isA<CandidateLost>());
    });
  });

  test('an announcement holds only the fields in the design', () {
    fakeAsync((async) {
      run(async, device('10.0.0.1').start(port: 4242));
      final records = network.messages.last.records;

      final target = (records[0].data as PtrData).target;
      final random = target.substring(0, 32);
      expect(random, matches(r'^[0-9a-f]{32}$'));
      expect(records.map((record) => record.name), [
        service,
        '$random.$service',
        '$random.$service',
        '$random.local',
      ]);
      expect(target, '$random.$service');
      expect((records[1].data as SrvData).port, 4242);
      expect((records[1].data as SrvData).target, '$random.local');
      expect((records[2].data as TxtData).strings, ['v=0']);
      expect((records[3].data as AddressData).bytes, [10, 0, 0, 1]);

      final everything = [
        for (final packet in network.sent) latin1.decode(packet.data),
      ].join().toLowerCase();
      expect(everything, isNot(contains(Platform.localHostname.toLowerCase())));
    });
  });

  test('the name changes on every start and every network change', () {
    fakeAsync((async) {
      final discovery = device('10.0.0.1');
      Set<String> names() => {
        for (final message in network.messages)
          for (final record in message.records)
            if (record.data case PtrData(:final target)) target,
      };
      run(async, discovery.start(port: 1));
      run(async, discovery.stop());
      run(async, discovery.start(port: 1));
      expect(names(), hasLength(2));

      network.links.single.changed.complete();
      async.flushMicrotasks();
      expect(names(), hasLength(3));
      expect(network.links, hasLength(1));
    });
  });

  test('a network change forgets old candidates and keeps retrying', () {
    fakeAsync((async) {
      var failures = 0;
      final log = <DiscoveryEvent>[];
      final discovery = MdnsDiscovery(
        openLink: () async {
          if (failures-- > 0) throw const SocketException('no network');
          return network.join('10.0.0.1');
        },
      )..events.listen(log.add);
      run(async, discovery.start(port: 1));
      network.deliver(announcement(), '10.0.0.9');
      async.flushMicrotasks();

      failures = 2;
      network.links.single.changed.complete();
      async.flushMicrotasks();
      expect(log.last, isA<CandidateLost>());
      expect(network.links, isEmpty);
      async.elapse(const Duration(seconds: 30));
      expect(network.links, hasLength(1));
    });
  });

  test('the claimed address is ignored in favour of the real one', () {
    fakeAsync((async) {
      final log = <DiscoveryEvent>[];
      run(async, device('10.0.0.1', log).start(port: 1));
      network.deliver(announcement(), '10.0.0.9');
      async.flushMicrotasks();
      expect(log.single.candidate.address.address, '10.0.0.9');
    });
  });

  test('announcements that should not count are ignored', () {
    fakeAsync((async) {
      final log = <DiscoveryEvent>[];
      final discovery = device('10.0.0.1', log);
      run(async, discovery.start(port: 1));
      network
        ..deliver(announcement(), '8.8.8.8')
        ..deliver(announcement(), '127.0.0.1')
        ..deliver(announcement(), '169.254.169.254')
        ..deliver(announcement(), '10.0.0.9', port: 9999)
        ..deliver(announcement(port: 0), '10.0.0.9')
        ..deliver(announcement(version: 'v=1'), '10.0.0.9')
        ..deliver(announcement(as: 'bedroom-laptop'), '10.0.0.9');
      async.flushMicrotasks();
      expect(log, isEmpty);
      expect(discovery.malformedPackets, 0);
      network.deliver(Uint8List(3), '10.0.0.9');
      async.flushMicrotasks();
      expect(discovery.malformedPackets, 1);
    });
  });

  test('goodbyes work in either form, but only from the same address', () {
    fakeAsync((async) {
      final log = <DiscoveryEvent>[];
      run(async, device('10.0.0.1', log).start(port: 1));
      final pointerGoodbye = DnsMessage.response([
        DnsRecord(service, 0, PtrData('$name.$service')),
      ]).toBytes();

      network
        ..deliver(announcement(), '10.0.0.9')
        ..deliver(announcement(ttl: 0), '10.0.0.66')
        ..deliver(pointerGoodbye, '10.0.0.66');
      async.flushMicrotasks();
      expect(log, hasLength(1));
      network.deliver(announcement(ttl: 0), '10.0.0.9');
      async.flushMicrotasks();
      expect(log, hasLength(2));
      network
        ..deliver(announcement(), '10.0.0.9')
        ..deliver(pointerGoodbye, '10.0.0.9');
      async.flushMicrotasks();
      expect(log, hasLength(4));
    });
  });

  test('a flood of queries cannot cause a flood of answers', () {
    fakeAsync((async) {
      run(async, device('10.0.0.1').start(port: 1));
      async.elapse(const Duration(seconds: 10));
      int answers() => network.messages.where((m) => m.isResponse).length;
      final before = answers();
      const query = DnsMessage.query([(name: service, type: DnsType.ptr)]);
      for (var i = 0; i < 1000; i++) {
        network.deliver(query.toBytes(), '10.0.0.66');
        async.elapse(const Duration(milliseconds: 10));
      }
      expect(answers() - before, inInclusiveRange(8, 11));
    });
  });

  test('it answers questions about itself and no others', () {
    fakeAsync((async) {
      run(async, device('10.0.0.1').start(port: 1));
      async.elapse(const Duration(seconds: 10));
      final target =
          (network.messages.firstWhere((m) => m.isResponse).records.first.data
                  as PtrData)
              .target;
      final host = '${target.substring(0, 32)}.local';

      bool isAnswered(String name, int type) {
        final before = network.sent.length;
        final query = DnsMessage.query([(name: name, type: type)]);
        network.deliver(query.toBytes(), '10.0.0.9');
        async.elapse(const Duration(seconds: 2));
        return network.sent.length > before + 1;
      }

      expect(isAnswered(service, DnsType.ptr), isTrue);
      expect(isAnswered(target, DnsType.srv), isTrue);
      expect(isAnswered(target, DnsType.txt), isTrue);
      expect(isAnswered(host, DnsType.a), isTrue);
      expect(isAnswered(host, DnsType.any), isTrue);
      expect(isAnswered('_ipp._tcp.local', DnsType.ptr), isFalse);
      expect(isAnswered(service, 47), isFalse);
    });
  });

  test('start and stop check how they are used', () async {
    final discovery = device('10.0.0.1');
    await discovery.stop();
    await expectLater(discovery.start(port: 0), throwsRangeError);
    await discovery.start(port: 1);
    await expectLater(discovery.start(port: 1), throwsStateError);
    await discovery.stop();
  });

  test('a failed start can be tried again', () async {
    var fail = true;
    final discovery = MdnsDiscovery(
      openLink: () async {
        if (fail) throw const SocketException('in use');
        return network.join('10.0.0.1');
      },
    );
    await expectLater(
      discovery.start(port: 1),
      throwsA(isA<SocketException>()),
    );
    fail = false;
    await discovery.start(port: 1);
    await discovery.stop();
  });

  test('stopping while the link is opening closes it', () async {
    final discovery = device('10.0.0.1');
    final starting = discovery.start(port: 1);
    await discovery.stop();
    await starting;
    expect(network.links, isEmpty);
    expect(network.sent, isEmpty);
  });

  test('only private IPv4 addresses count as local', () {
    bool isLocal(String address) => isPrivateAddress(InternetAddress(address));
    expect(
      ['10.1.2.3', '172.16.0.1', '172.31.0.1', '192.168.1.1'].every(isLocal),
      isTrue,
    );
    expect(
      [
        '172.15.0.1',
        '172.32.0.1',
        '192.169.0.1',
        '1.1.1.1',
        '::1',
      ].any(isLocal),
      isFalse,
    );
  });
}
