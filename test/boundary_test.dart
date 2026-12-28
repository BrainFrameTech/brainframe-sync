// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:io';

import 'package:test/test.dart';

/// Checks the rules in CLAUDE.md that a reviewer could easily miss.
void main() {
  List<File> dartFiles(String directory) => Directory(directory)
      .listSync(recursive: true)
      .whereType<File>()
      .where((file) => file.path.endsWith('.dart'))
      .toList();

  String slashed(File file) => file.path.replaceAll(r'\', '/');

  test('only crdt_types.dart imports crdt_lf or hlc_dart', () {
    final direct = RegExp(r'''['"]package:(crdt_lf|hlc_dart)/''');
    final offenders = [
      for (final file in dartFiles('lib'))
        if (slashed(file) != 'lib/src/crdt_types.dart' &&
            direct.hasMatch(file.readAsStringSync()))
          slashed(file),
    ];
    expect(offenders, isEmpty);
  });

  test('lib never uses Flutter, a database or the file system', () {
    final banned = RegExp(
      r'''['"]package:(flutter|sqlite3|crdt_lf_sqlite)/'''
      r'|\b(File|Directory|RandomAccessFile|FileSystemEntity)\b\s*[.(]',
    );
    final offenders = [
      for (final file in dartFiles('lib'))
        if (banned.hasMatch(file.readAsStringSync())) slashed(file),
    ];
    expect(offenders, isEmpty);
  });

  test('the public API leaves the wire format private', () {
    // The rest of src/connection carries the handshake, the knock and the
    // messages on the wire, which may change freely while the wire format is
    // version 0. What the app needs from it is exported by name, and nothing
    // else is exported at all.
    const allowed = {
      'connection': 'show Connection, maxSyncMessage;',
      'connection_key': ';',
      'connection_policy': ';',
      'ensemble_id': ';',
      'knock': 'show LocalEngram;',
      'known_address': 'show AddressSource, isPublicAddress;',
      'limits': ';',
    };
    final exports = {
      for (final line in File('lib/brainframe_sync.dart').readAsLinesSync())
        if (RegExp(
              r"^export 'src/connection/(\w+)\.dart'(.*)$",
            ).firstMatch(line)
            case final match?)
          match[1]!: match[2]!.trim(),
    };
    expect(exports, allowed);
  });

  test('every Dart file carries the MPL notice', () {
    const notice = 'subject to the terms of the Mozilla Public';
    final offenders = [
      for (final directory in ['lib', 'test', 'tool', 'example'])
        for (final file in dartFiles(directory))
          if (!file.readAsStringSync().contains(notice)) slashed(file),
    ];
    expect(offenders, isEmpty);
  });
}
