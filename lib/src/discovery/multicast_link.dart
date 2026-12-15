// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

/// Sends and receives mDNS packets on every network this device is on.
abstract interface class MulticastLink {
  /// Packets from the network, including this device's own.
  Stream<Datagram> get packets;

  /// Completes when the device's networks change and a new link is needed.
  Future<void> get networkChanged;

  /// Sends one packet to each network. [build] gets this device's address on
  /// that network.
  void send(Uint8List Function(InternetAddress self) build);

  /// Closes the link.
  void close();
}

/// Lists the network interfaces to use.
typedef ListInterfaces = Future<List<NetworkInterface>> Function();

/// A [MulticastLink] over UDP.
final class UdpMulticastLink implements MulticastLink {
  UdpMulticastLink._(this._socket, this._interfaces, this._list) {
    _subscription = _socket.listen(
      (event) {
        if (event != RawSocketEvent.read) return;
        final packet = _socket.receive();
        if (packet != null) _packets.add(packet);
      },
      // Errors here come from sending to a network that has gone away. The
      // check below notices that.
      onError: (Object _) {},
    );
    _check = Timer.periodic(checkInterval, (_) => _checkNetworks());
  }

  /// Joins mDNS on every interface that [listInterfaces] returns.
  ///
  /// Throws a [SocketException] if the mDNS port can't be shared.
  static Future<UdpMulticastLink> open({
    ListInterfaces listInterfaces = _ipv4Interfaces,
  }) async {
    final interfaces = await listInterfaces();
    final socket = await RawDatagramSocket.bind(
      InternetAddress.anyIPv4,
      port,
      // The system's own mDNS service is usually on this port already.
      reuseAddress: true,
      reusePort: !Platform.isWindows,
      ttl: 255,
    );
    socket
      ..multicastHops = 255
      ..multicastLoopback = true; // For other peers on this device.
    for (final interface in interfaces) {
      try {
        socket.joinMulticast(group, interface);
      } on SocketException {
        // Some interfaces, such as VPN tunnels, don't do multicast.
      }
    }
    return UdpMulticastLink._(socket, interfaces, listInterfaces);
  }

  /// The mDNS port.
  static const port = 5353;

  /// The mDNS group address.
  static final group = InternetAddress('224.0.0.251');

  /// How often to check whether the device's networks changed.
  static const checkInterval = Duration(seconds: 15);

  final RawDatagramSocket _socket;
  final List<NetworkInterface> _interfaces;
  final ListInterfaces _list;
  final _packets = StreamController<Datagram>();
  final _changed = Completer<void>();
  late final StreamSubscription<RawSocketEvent> _subscription;
  late final Timer _check;

  @override
  Stream<Datagram> get packets => _packets.stream;

  @override
  Future<void> get networkChanged => _changed.future;

  @override
  void send(Uint8List Function(InternetAddress self) build) {
    for (final interface in _interfaces) {
      final self = interface.addresses.first;
      try {
        _socket
          ..setRawOption(
            RawSocketOption(
              RawSocketOption.levelIPv4,
              RawSocketOption.IPv4MulticastInterface,
              self.rawAddress,
            ),
          )
          ..send(build(self), group, port);
      } on OSError {
        // The address has gone. The next check reports the change.
      } on SocketException {
        // This network is down. The others may still work.
      }
    }
  }

  @override
  void close() {
    _check.cancel();
    unawaited(_subscription.cancel());
    _socket.close();
    unawaited(_packets.close());
  }

  Future<void> _checkNetworks() async {
    final List<NetworkInterface> now;
    try {
      now = await _list();
    } on SocketException {
      return; // Try again at the next check.
    }
    if (!_changed.isCompleted && _describe(now) != _describe(_interfaces)) {
      _changed.complete();
    }
  }

  static String _describe(List<NetworkInterface> interfaces) => ([
    for (final interface in interfaces)
      for (final address in interface.addresses)
        '${interface.name} ${address.address}',
  ]..sort()).join('\n');

  static Future<List<NetworkInterface>> _ipv4Interfaces() =>
      NetworkInterface.list(type: InternetAddressType.IPv4);
}
