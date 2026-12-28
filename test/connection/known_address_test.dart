// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

@Timeout(Duration(seconds: 30))
library;

import 'dart:io';

import 'package:brainframe_sync/src/connection/known_address.dart';
import 'package:test/test.dart';

void main() {
  group('public addresses', () {
    for (final address in [
      '8.8.8.8',
      '1.1.1.1',
      '9.255.255.255',
      '11.0.0.0',
      '100.63.255.255',
      '100.128.0.0',
      '126.255.255.255',
      '128.0.0.0',
      '169.253.255.255',
      '172.15.255.255',
      '172.32.0.0',
      '192.167.255.255',
      '192.169.0.0',
      '198.17.255.255',
      '198.20.0.0',
      '223.255.255.255',
      '2606:4700:4700::1111',
      '2a00:1450:4001:80b::200e',
      '2001:200::1',
      '3ffe::1',
    ]) {
      test(
        address,
        () => expect(isPublicAddress(InternetAddress(address)), isTrue),
      );
    }
  });

  group('addresses a hosted peer refuses when learned', () {
    for (final (address, what) in [
      ('0.0.0.0', 'unspecified'),
      ('0.1.2.3', '"this network"'),
      ('10.0.0.1', 'private'),
      ('10.255.255.255', 'private'),
      ('100.64.0.1', 'shared, Tailscale'),
      ('100.127.255.255', 'shared'),
      ('127.0.0.1', 'loopback'),
      ('127.1.2.3', 'loopback'),
      ('169.254.169.254', 'link-local, cloud metadata'),
      ('172.16.0.1', 'private'),
      ('172.31.255.255', 'private'),
      ('192.0.0.8', 'protocol assignments'),
      ('192.0.2.1', 'documentation'),
      ('192.88.99.1', '6to4 relays'),
      ('192.168.1.1', 'private'),
      ('198.18.0.1', 'benchmarking'),
      ('198.19.255.255', 'benchmarking'),
      ('198.51.100.1', 'documentation'),
      ('203.0.113.9', 'documentation'),
      ('224.0.0.251', 'multicast'),
      ('239.255.255.250', 'multicast'),
      ('240.0.0.1', 'reserved'),
      ('255.255.255.255', 'broadcast'),
      ('::', 'unspecified'),
      ('::1', 'loopback'),
      ('::ffff:127.0.0.1', 'IPv4 mapped, loopback'),
      ('::ffff:8.8.8.8', 'IPv4 mapped, even public'),
      ('::127.0.0.1', 'IPv4 compatible'),
      ('64:ff9b::7f00:1', 'NAT64'),
      ('2002:7f00:1::', '6to4'),
      ('2001:0:4136:e378::1', 'Teredo'),
      ('2001:db8::1', 'documentation'),
      ('3fff::1', 'documentation'),
      ('fe80::1', 'link-local'),
      ('fc00::1', 'unique-local'),
      ('fd12:3456::1', 'unique-local'),
      ('ff02::fb', 'multicast'),
      ('4000::1', 'not yet assigned'),
    ]) {
      test(
        '$address, $what',
        () => expect(isPublicAddress(InternetAddress(address)), isFalse),
      );
    }
  });
}
