// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'candidate_table.dart';
import 'dns_message.dart';
import 'multicast_link.dart';
import 'peer_discovery.dart';

/// [PeerDiscovery] over mDNS, in plain Dart.
///
/// For desktops, the Raspberry Pi and peers with no user interface. Phones
/// should use the system's own service instead. IPv4 only.
final class MdnsDiscovery implements PeerDiscovery {
  /// Creates a discovery that is not running yet.
  ///
  /// [openLink] replaces the network in tests.
  MdnsDiscovery({this._openLink = UdpMulticastLink.open});

  /// The service type every peer announces.
  static const serviceType = '_brainframe._tcp.local';

  /// The version of the announcement format.
  static const version = 0;

  static const _versionEntry = 'v=$version';
  static const _lifetime = CandidateTable.maxLifetime;
  static const _queryInterval = Duration(seconds: 60);
  static const _minimumGap = Duration(seconds: 1);
  static const _retryInterval = Duration(seconds: 15);
  static final _namePattern = RegExp(r'^[0-9a-f]{32}$');

  final Future<MulticastLink> Function() _openLink;
  final _random = Random.secure();
  final _events = StreamController<DiscoveryEvent>.broadcast();
  late final _table = CandidateTable(_events.add);

  _Session? _session;
  int _malformedPackets = 0;

  /// How many unreadable packets have been dropped. Other devices' mistakes
  /// count too, so a small number is normal.
  int get malformedPackets => _malformedPackets;

  @override
  Stream<DiscoveryEvent> get events => _events.stream;

  @override
  Future<void> start({required int port}) async {
    checkPort(port);
    if (_session != null) throw StateError('Discovery is already running');
    final session = _session = _Session(port, _newName());
    try {
      await _connect(session);
    } on Object {
      if (identical(_session, session)) _session = null;
      rethrow;
    }
  }

  @override
  Future<void> stop() async {
    final session = _session;
    if (session == null) return;
    _session = null;
    _disconnect(session);
  }

  Future<void> _connect(_Session session) async {
    final link = await _openLink();
    if (!identical(_session, session)) {
      link.close(); // Stopped while the link was opening.
      return;
    }
    session.link = link;
    link.packets.listen((packet) => _receive(session, packet));
    unawaited(link.networkChanged.then((_) => _changeNetwork(session)));
    _query(session);
    _announce(session);
    // mDNS asks for at least two announcements, in case one is lost.
    session.timers.add(
      Timer(_minimumGap * 2, () {
        _query(session);
        _announceSoon(session);
      }),
    );
    // Each query makes peers announce again, which keeps them in the table.
    session.timers.add(Timer.periodic(_queryInterval, (_) => _query(session)));
  }

  void _disconnect(_Session session) {
    for (final timer in session.timers) {
      timer.cancel();
    }
    session.pendingAnnouncement?.cancel();
    session.cooldown?.cancel();
    if (session.link case final link?) {
      _send(session, ttl: 0);
      link.close();
    }
    _table.clear();
  }

  /// Starts again under a new name, so the old one can't be followed here.
  Future<void> _changeNetwork(_Session old) async {
    if (!identical(_session, old)) return;
    _disconnect(old);
    final session = _session = _Session(old.port, _newName());
    try {
      await _connect(session);
    } on SocketException {
      session.timers.add(Timer(_retryInterval, () => _changeNetwork(session)));
    }
  }

  void _query(_Session session) {
    const query = DnsMessage.query([(name: serviceType, type: DnsType.ptr)]);
    session.link?.send((_) => query.toBytes());
  }

  void _announce(_Session session) {
    _send(session, ttl: _lifetime.inSeconds);
    session.cooldown = Timer(_minimumGap, () {});
  }

  /// Announces after a short random wait, at most about once a second, however
  /// many queries arrive.
  void _announceSoon(_Session session) {
    if (session.pendingAnnouncement?.isActive ?? false) return;
    final wait = Duration(milliseconds: 20 + _random.nextInt(100));
    final isCoolingDown = session.cooldown?.isActive ?? false;
    session.pendingAnnouncement = Timer(
      isCoolingDown ? _minimumGap + wait : wait,
      () => _announce(session),
    );
  }

  void _send(_Session session, {required int ttl}) {
    DnsRecord record(String name, DnsData data) => DnsRecord(name, ttl, data);
    session.link?.send(
      (self) => DnsMessage.response([
        record(serviceType, PtrData(session.instance)),
        record(session.instance, SrvData(session.port, session.host)),
        record(session.instance, const TxtData([_versionEntry])),
        record(session.host, AddressData(self.rawAddress)),
      ]).toBytes(),
    );
  }

  void _receive(_Session session, Datagram packet) {
    if (!identical(_session, session)) return;
    final DnsMessage message;
    try {
      message = DnsMessage.parse(packet.data);
    } on FormatException {
      _malformedPackets++;
      return;
    }
    if (message.isResponse) {
      _handleResponse(session, packet, message);
    } else if (message.questions.any(session.isAbout)) {
      _announceSoon(session);
    }
  }

  void _handleResponse(_Session session, Datagram packet, DnsMessage message) {
    // mDNS requires responses to come from its own port.
    if (packet.port != UdpMulticastLink.port) return;
    if (!isPrivateAddress(packet.address)) return;

    final current = {
      for (final record in message.records)
        if (record.data case TxtData(:final strings))
          if (strings.contains(_versionEntry)) record.name,
    };
    for (final DnsRecord(:name, :ttl, :data) in message.records) {
      if (data is PtrData && name == serviceType && ttl == 0) {
        final peer = _peerName(data.target);
        if (peer != null) _table.goodbye(packet.address, peer);
      }
      if (data is! SrvData) continue;
      final peer = _peerName(name);
      if (peer == null || peer == session.name) continue;
      if (ttl == 0) {
        _table.goodbye(packet.address, peer);
      } else if (data.port != 0 && current.contains(name)) {
        // The packet's own address, never the one it claims.
        _table.announce(
          Candidate(name: peer, address: packet.address, port: data.port),
          Duration(seconds: ttl),
        );
      }
    }
  }

  /// The random name in a service instance's full name, or null if it isn't
  /// one of ours.
  static String? _peerName(String instance) {
    const suffix = '.$serviceType';
    if (!instance.endsWith(suffix)) return null;
    final name = instance.substring(0, instance.length - suffix.length);
    return _namePattern.hasMatch(name) ? name : null;
  }

  String _newName() => [
    for (var i = 0; i < 16; i++)
      _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ].join();
}

/// Whether [address] is in one of the IPv4 ranges set aside for local networks.
bool isPrivateAddress(InternetAddress address) {
  if (address.type != InternetAddressType.IPv4) return false;
  return switch (address.rawAddress) {
    [10, ...] => true,
    [172, >= 16 && <= 31, ...] => true,
    [192, 168, ...] => true,
    _ => false,
  };
}

/// One run under one random name.
final class _Session {
  _Session(this.port, this.name);

  final int port;
  final String name;
  final timers = <Timer>[];
  MulticastLink? link;
  Timer? pendingAnnouncement;
  Timer? cooldown;

  String get instance => '$name.${MdnsDiscovery.serviceType}';
  String get host => '$name.local';

  bool isAbout(DnsQuestion question) => switch (question.type) {
    DnsType.ptr => question.name == MdnsDiscovery.serviceType,
    DnsType.srv || DnsType.txt => question.name == instance,
    DnsType.a => question.name == host,
    DnsType.any => [
      MdnsDiscovery.serviceType,
      instance,
      host,
    ].contains(question.name),
    _ => false,
  };
}
