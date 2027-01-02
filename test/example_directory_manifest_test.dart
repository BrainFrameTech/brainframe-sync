// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

@TestOn('linux || mac-os')
@Timeout(Duration(minutes: 1))
library;

// The manifest sync.dart's "directory" command sends: what it lists, and
// every limit a receiver holds another device's manifest to.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';

import '../example/directory_manifest.dart';

void main() {
  late Directory scratch;

  setUp(() async {
    scratch = await Directory.systemTemp.createTemp('manifest-');
  });

  tearDown(() => scratch.delete(recursive: true));

  final zeros = '0' * 64;

  Uint8List manifestOf(List<Map<String, Object?>> entries) =>
      utf8.encode(jsonEncode({'version': 0, 'entries': entries}));

  Map<String, Object?> file(String path, {int size = 1}) => {
    'path': path,
    'size': size,
    'sha256': zeros,
  };

  void refuses(Uint8List manifest, String why, {int fileCap = 1000}) => expect(
    () => decodeManifest(manifest, fileCap: fileCap),
    throwsA(
      isA<FormatException>().having((e) => e.message, 'message', contains(why)),
    ),
  );

  test('a directory is listed as it stands, and reads back the same', () async {
    final root = Directory('${scratch.path}/tree')..createSync();
    Directory('${root.path}/empty').createSync();
    Directory('${root.path}/a/b').createSync(recursive: true);
    File('${root.path}/a/b/deep.txt').writeAsStringSync('deep');
    File('${root.path}/with space.txt').writeAsStringSync('spaced');
    File('${root.path}/nothing').writeAsBytesSync([]);
    final run = File('${root.path}/run.sh')..writeAsStringSync('#!/bin/sh\n');
    await Process.run('chmod', ['+x', run.path]);
    Link('${root.path}/link').createSync('${root.path}/a');

    final walked = await walkTree(root, fileCap: 1000);
    expect(walked.skipped, ['link']);
    final byPath = {for (final e in walked.entries) e.path: e};
    expect(byPath.keys.toSet(), {
      'a',
      'a/b',
      'a/b/deep.txt',
      'empty',
      'nothing',
      'run.sh',
      'with space.txt',
    });
    expect(byPath['empty']!.isFolder, isTrue);
    expect(byPath['a/b/deep.txt']!.size, 4);
    expect(byPath['run.sh']!.executable, isTrue);
    expect(byPath['with space.txt']!.executable, isFalse);
    expect(byPath['nothing']!.size, 0);

    final back = decodeManifest(encodeManifest(walked.entries), fileCap: 1000);
    expect(
      [for (final e in back) e.path],
      [for (final e in walked.entries) e.path],
    );
    for (final (i, entry) in back.indexed) {
      final was = walked.entries[i];
      expect(entry.isFolder, was.isFolder);
      expect(entry.size, was.size);
      expect(entry.sha256, was.sha256);
      expect(entry.executable, was.executable);
    }
  });

  test('walking refuses a file over the cap before hashing', () async {
    final root = Directory('${scratch.path}/big')..createSync();
    File('${root.path}/big.bin').writeAsBytesSync(Uint8List(1001));
    await expectLater(
      walkTree(root, fileCap: 1000),
      throwsA(isA<FormatException>()),
    );
  });

  test('walking refuses more entries than a manifest holds', () async {
    final root = Directory('${scratch.path}/many')..createSync();
    for (var i = 0; i <= mostEntries; i++) {
      Directory('${root.path}/$i').createSync();
    }
    await expectLater(
      walkTree(root, fileCap: 1000),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          contains('more than $mostEntries'),
        ),
      ),
    );
  });

  test('a path that could leave the directory is refused', () {
    for (final path in [
      '../escape',
      'a/../../escape',
      '/etc/passwd',
      'a//b',
      'a/./b',
      'a/',
      '',
    ]) {
      refuses(manifestOf([file(path)]), 'path');
    }
    refuses(manifestOf([file(r'a\..\escape')]), 'no folder may hold');
  });

  test('a name with control characters is refused', () {
    refuses(manifestOf([file('a\u001b[2Jb')]), 'control characters');
    refuses(manifestOf([file('a\u0000b')]), 'control characters');
    refuses(manifestOf([file('a\nb')]), 'control characters');
  });

  test('a path ending in slashes lists the same', () async {
    final root = Directory('${scratch.path}/slashed')..createSync();
    File('${root.path}/sub/f').createSync(recursive: true);
    for (final given in [root.path, '${root.path}/', '${root.path}//']) {
      final walked = await walkTree(Directory(given), fileCap: 1000);
      expect([for (final e in walked.entries) e.path], ['sub', 'sub/f']);
    }
  });

  test('a name too long for a filesystem is refused', () {
    refuses(manifestOf([file('a' * (mostNameBytes + 1))]), 'a name longer');
    expect(
      decodeManifest(
        manifestOf([file('${'a' * mostNameBytes}/${'b' * 250}')]),
        fileCap: 1000,
      ),
      hasLength(1),
    );
  });

  test('a path too long or too deep is refused', () {
    // 32 names of 15 bytes and 31 slashes: 511 bytes, 32 deep.
    final long = List.filled(mostDepth, 'abcdefghijklmno').join('/');
    expect(
      decodeManifest(manifestOf([file(long)]), fileCap: 1000),
      hasLength(1),
    );
    refuses(manifestOf([file('${long}xy')]), 'longer than $mostPathBytes');
    // Two bytes a character in UTF-8: counted in bytes, not characters.
    final accented = List.filled(32, 'éééééééé').join('/');
    refuses(manifestOf([file(accented)]), 'longer than $mostPathBytes');
    refuses(
      manifestOf([file(List.filled(mostDepth + 1, 'd').join('/'))]),
      'deeper',
    );
  });

  test('an entry listed twice, or a file where a folder must be, is '
      'refused', () {
    refuses(manifestOf([file('x'), file('x')]), 'twice');
    refuses(
      manifestOf([
        file('x'),
        {'path': 'x', 'folder': true},
      ]),
      'twice',
    );
    refuses(manifestOf([file('x'), file('x/y')]), 'a file');
    refuses(
      manifestOf([
        file('x'),
        {'path': 'x/y/z', 'folder': true},
      ]),
      'a file',
    );
  });

  test('a manifest nested deeper than one is refused before parsing', () {
    // Deep enough to overflow a parser's stack, were it parsed.
    final deep = Uint8List.fromList(
      utf8.encode('${'[' * 1000000}${']' * 1000000}'),
    );
    expect(
      () => decodeManifest(deep, fileCap: 1 << 20),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          contains('nested too deep'),
        ),
      ),
    );
    // A string may hold brackets, as a name may.
    expect(
      decodeManifest(manifestOf([file('a[[[[b')]), fileCap: 1000),
      hasLength(1),
    );
  });

  test('paths that differ only in case are refused', () {
    // On a filesystem that can't tell them apart they'd be one file.
    refuses(manifestOf([file('Report'), file('report')]), 'only in case');
    refuses(
      manifestOf([
        {'path': 'Docs', 'folder': true},
        file('docs'),
      ]),
      'only in case',
    );
    refuses(manifestOf([file('A'), file('a/b')]), 'a file');
  });

  test('a file over the cap, or with no size or hash, is refused', () {
    refuses(manifestOf([file('x', size: 1001)]), 'file cap');
    refuses(manifestOf([file('x', size: -1)]), 'file cap');
    refuses(
      manifestOf([
        {'path': 'x', 'size': 1},
      ]),
      'SHA-256',
    );
    refuses(
      manifestOf([
        {'path': 'x', 'size': 1, 'sha256': 'Z' * 64},
      ]),
      'SHA-256',
    );
  });

  test('more entries than a manifest holds are refused', () {
    refuses(
      manifestOf([
        for (var i = 0; i <= mostEntries; i++) {'path': '$i', 'folder': true},
      ]),
      'more than $mostEntries',
    );
  });

  test('something not a manifest, or too long, is refused', () {
    refuses(utf8.encode('not json'), 'isn\'t a manifest');
    refuses(utf8.encode('[]'), 'version 0');
    refuses(utf8.encode('{"version":1,"entries":[]}'), 'version 0');
    refuses(utf8.encode('{"version":0}'), 'no entries');
    refuses(Uint8List(mostManifestBytes + 1), 'longer');
  });
}
