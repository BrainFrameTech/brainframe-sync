// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

@TestOn('linux')
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:brainframe_sync/src/discovery/multicast_link.dart';
import 'package:test/test.dart';

void main() {
  // Real sockets, but only on the loopback interface, so the test sends
  // nothing to the network it runs on.
  Future<List<NetworkInterface>> loopback() async => [
    for (final interface in await NetworkInterface.list(
      includeLoopback: true,
      type: InternetAddressType.IPv4,
    ))
      if (interface.addresses.first.isLoopback) interface,
  ];

  test('a packet travels between two links on the same device', () async {
    final a = await UdpMulticastLink.open(listInterfaces: loopback);
    final b = await UdpMulticastLink.open(listInterfaces: loopback);
    addTearDown(a.close);
    addTearDown(b.close);
    a.packets.listen((_) {});

    final marker = [...'brainframe test $pid'.codeUnits];
    // Other programs may be using mDNS on this machine too.
    final received = b.packets.firstWhere(
      (packet) => String.fromCharCodes(packet.data).endsWith(' test $pid'),
    );
    a.send((self) => Uint8List.fromList([...self.rawAddress, ...marker]));

    final packet = await received.timeout(const Duration(seconds: 5));
    expect(packet.data.take(4), [127, 0, 0, 1]);
    expect(packet.address.address, '127.0.0.1');
    expect(packet.port, UdpMulticastLink.port);
  });
}
