// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:io';

import 'package:brainframe_sync/brainframe_sync.dart';
import 'package:test/test.dart';

void main() {
  test('new names are random and have the expected form', () {
    final names = {for (var i = 0; i < 100; i++) Announcement.newName()};
    expect(names, hasLength(100));
    expect(names.every(Announcement.isName), isTrue);
  });

  test('anything else is not a name of ours', () {
    for (final name in ['bedroom-laptop', 'AB' * 16, 'ab' * 15, 'ab' * 17]) {
      expect(Announcement.isName(name), isFalse, reason: name);
    }
  });

  test('only private IPv4 addresses count as local', () {
    bool isLocal(String address) =>
        Announcement.isPrivateAddress(InternetAddress(address));
    for (final address in [
      '10.1.2.3',
      '172.16.0.1',
      '172.31.0.1',
      '192.168.1.1',
    ]) {
      expect(isLocal(address), isTrue, reason: address);
    }
    for (final address in [
      '172.15.0.1',
      '172.32.0.1',
      '192.169.0.1',
      '1.1.1.1',
      '127.0.0.1',
      '169.254.1.1',
      '::1',
      'fd00::1',
    ]) {
      expect(isLocal(address), isFalse, reason: address);
    }
  });
}
