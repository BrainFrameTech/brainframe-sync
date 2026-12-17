// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:io';
import 'dart:math';

/// The rules every implementation of discovery follows, so that peers on
/// different platforms understand each other. See
/// docs/design/peer-discovery.md.
abstract final class Announcement {
  /// The DNS-SD service type, without the `.local` domain.
  static const serviceType = '_brainframe._tcp';

  /// The version of the announcement format.
  static const version = 0;

  /// The one text entry an announcement carries.
  static const versionEntry = 'v=$version';

  static final _namePattern = RegExp(r'^[0-9a-f]{32}$');
  static final _random = Random.secure();

  /// A new random name: 16 random bytes, written in hex.
  static String newName() => [
    for (var i = 0; i < 16; i++)
      _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ].join();

  /// Whether [name] has the form [newName] produces. Anything else, such as a
  /// device name, is not one of ours.
  static bool isName(String name) => _namePattern.hasMatch(name);

  /// Whether [address] is in one of the IPv4 ranges set aside for local
  /// networks. Only these are accepted from discovery.
  static bool isPrivateAddress(InternetAddress address) {
    if (address.type != InternetAddressType.IPv4) return false;
    return switch (address.rawAddress) {
      [10, ...] => true,
      [172, >= 16 && <= 31, ...] => true,
      [192, 168, ...] => true,
      _ => false,
    };
  }
}
