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
    // The rest of src carries the handshake, the knock, the wire messages and
    // the transfers behind a session, which may change freely while the wire
    // format is version 0. What the app needs is exported by name, and
    // nothing else is exported at all.
    const allowed = {
      'connection/connection': 'show Connection, maxSyncMessage;',
      'connection/connection_key': ';',
      'connection/connection_policy': ';',
      'connection/ensemble_id': ';',
      'connection/knock': 'show LocalEngram;',
      'connection/known_address': 'show AddressSource, isPublicAddress;',
      'connection/limits': ';',
      'crdt_types': ';',
      'discovery/announcement': ';',
      'discovery/candidate_table': ';',
      'discovery/in_memory_discovery': ';',
      'discovery/mdns_discovery': 'show MdnsDiscovery;',
      'discovery/peer_discovery': ';',
      'records/catch_up':
          'show CatchUpResult, NoteIndex, NoteSummary, VersionEntry, '
          'bucketCount, bucketOf;',
      'records/document_id': ';',
      'records/engram_limits': ';',
      'records/file_seal': 'show FileName, fileName;',
      'records/file_transfer':
          'show FileOutcome, FileResult, FileSink, FileStore, FileTarget, '
          'FileWant;',
      'records/record_budget': ';',
      'records/record_check':
          'show RecordCheck, RecordCheckUnanswered, RecordChecker, '
          'RecordPolicy, Signer, Verdict, VerdictReason, WriterStanding;',
      'records/record_format':
          'show Dependency, RecordHash, RecordHeader, maxDependencies;',
      'records/record_keys':
          'show EngramKey, KeyId, SigningKey, SigningKeyPair;',
      'records/record_seal': 'show SealedRecord, sealEditRecord;',
      'records/record_session':
          'show OtherVersion, RecordLimits, RecordSession, RecordStore, '
          'SessionEnd, SessionEnded, maxOffersWaiting;',
      'records/record_transport':
          'show NotWanted, OfferEntry, RecordAnswer, Refusal, Refused, '
          'Stored, maxOfferEntries;',
      'sync_peer': ';',
    };
    // Each export whole, however the formatter breaks its lines.
    final exports = {
      for (final match in RegExp(
        r"^export 'src/([\w/]+)\.dart'([^;]*;)",
        multiLine: true,
      ).allMatches(File('lib/brainframe_sync.dart').readAsStringSync()))
        match[1]!: match[2]!.replaceAll(RegExp(r'\s+'), ' ').trim(),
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
