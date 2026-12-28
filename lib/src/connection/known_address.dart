// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:io';
import 'dart:typed_data';

/// Where a known address came from (docs/design/connection.md, decision 10).
enum AddressSource {
  /// A person typed it in: any address is allowed, a private one included.
  enteredByPerson,

  /// Anywhere else, such as another peer, a relay or a lookup service. A
  /// hosted peer calls it only at a public address.
  learned,
}

/// Looks up the addresses of a host name.
typedef Lookup = Future<List<InternetAddress>> Function(String host);

/// The longest host name DNS allows.
const maxHostLength = 253;

/// Whether [address] is a public one, on the internet at large.
///
/// Everything else is refused when a hosted peer calls an address it learned:
/// private, loopback, link-local (where cloud servers answer questions about
/// themselves), shared (CGNAT, Tailscale), unique-local, unspecified,
/// multicast, broadcast, and the ranges reserved for documentation, testing
/// and future use. So is an IPv4 address carried inside IPv6, as mapped,
/// NAT64, 6to4 and Teredo addresses do, since what it reaches depends on the
/// network.
bool isPublicAddress(InternetAddress address) => switch (address.type) {
  InternetAddressType.IPv4 => _publicV4(address.rawAddress),
  InternetAddressType.IPv6 => _publicV6(address.rawAddress),
  _ => false,
};

bool _publicV4(Uint8List a) => !_v4Refused.any((range) => range.has(a));

bool _publicV6(Uint8List a) =>
    // Only 2000::/3 is global unicast.
    (a[0] & 0xe0) == 0x20 && !_v6Refused.any((range) => range.has(a));

final _v4Refused = [
  _Range([0, 0, 0, 0], 8), // "this network"
  _Range([10, 0, 0, 0], 8), // private
  _Range([100, 64, 0, 0], 10), // shared, CGNAT
  _Range([127, 0, 0, 0], 8), // loopback
  _Range([169, 254, 0, 0], 16), // link-local
  _Range([172, 16, 0, 0], 12), // private
  _Range([192, 0, 0, 0], 24), // protocol assignments
  _Range([192, 0, 2, 0], 24), // documentation
  _Range([192, 88, 99, 0], 24), // 6to4 relays
  _Range([192, 168, 0, 0], 16), // private
  _Range([198, 18, 0, 0], 15), // benchmarking
  _Range([198, 51, 100, 0], 24), // documentation
  _Range([203, 0, 113, 0], 24), // documentation
  _Range([224, 0, 0, 0], 4), // multicast
  _Range([240, 0, 0, 0], 4), // reserved, and broadcast
];

final _v6Refused = [
  _Range([0x20, 0x01, 0, 0], 23), // protocol assignments, Teredo among them
  _Range([0x20, 0x01, 0x0d, 0xb8], 32), // documentation
  _Range([0x20, 0x02, 0, 0], 16), // 6to4
  _Range([0x3f, 0xff, 0, 0], 20), // documentation
];

final class _Range {
  const _Range(this.start, this.bits);

  final List<int> start;
  final int bits;

  bool has(Uint8List address) {
    for (var bit = 0; bit < bits; bit += 8) {
      final left = bits - bit;
      final mask = left >= 8 ? 0xff : (0xff << (8 - left)) & 0xff;
      final byte = bit ~/ 8;
      final wanted = byte < start.length ? start[byte] : 0;
      if (address[byte] & mask != wanted & mask) return false;
    }
    return true;
  }
}
