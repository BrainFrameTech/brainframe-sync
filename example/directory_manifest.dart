// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

// What sync.dart's "directory" command sends first: a list of a directory's
// folders and files, each file by its size and SHA-256, so the other devices
// can build the same tree and fetch each file by its hash. It plays the app,
// like the rest of the examples: the package never touches files.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart' show Sha256;

/// The most folders and files one directory may hold.
const mostEntries = 10000;

/// The longest path within the directory, in bytes of UTF-8.
const mostPathBytes = 512;

/// The longest name of one folder or file in it, in bytes of UTF-8: what
/// most filesystems take.
const mostNameBytes = 255;

/// The most folders deep a path may go.
const mostDepth = 32;

/// The largest manifest: enough for [mostEntries] of the longest paths.
const mostManifestBytes = 8 * 1024 * 1024;

/// A folder or file in the directory, by its path within it, with `/`
/// between folders.
final class TreeEntry {
  TreeEntry.folder(this.path) : size = 0, sha256 = null, executable = false;

  TreeEntry.file(
    this.path, {
    required this.size,
    required Uint8List this.sha256,
    required this.executable,
  });

  final String path;

  /// Null for a folder.
  final Uint8List? sha256;
  final int size;
  final bool executable;

  bool get isFolder => sha256 == null;
}

/// A directory as [walkTree] found it.
typedef Walked = ({List<TreeEntry> entries, List<String> skipped});

/// Lists every folder and file under [root], hashing each file. Links and
/// anything else neither folder nor file are skipped, and named in
/// `skipped`. Past [mostEntries], a path past [mostPathBytes] or
/// [mostDepth], or a file over [fileCap], it throws a [FormatException]
/// saying so, before hashing anything.
Future<Walked> walkTree(Directory root, {required int fileCap}) async {
  final base = withoutTrailingSlashes(root.path);
  final found = <(String, FileStat)>[];
  final skipped = <String>[];
  await for (final entity in Directory(
    base,
  ).list(recursive: true, followLinks: false)) {
    final path = entity.path.substring(base.length + 1).replaceAll(r'\', '/');
    final stat = await FileStat.stat(entity.path);
    if (entity is Link ||
        (stat.type != FileSystemEntityType.file &&
            stat.type != FileSystemEntityType.directory)) {
      skipped.add(path);
      continue;
    }
    if (pathProblem(path) case final problem?) {
      throw FormatException('$path: $problem');
    }
    if (found.length >= mostEntries) {
      throw const FormatException(
        'It holds more than $mostEntries folders and files.',
      );
    }
    if (stat.type == FileSystemEntityType.file && stat.size > fileCap) {
      throw FormatException(
        '$path is ${stat.size} bytes, over the engram\'s file cap of '
        '$fileCap.',
      );
    }
    found.add((path, stat));
  }
  found.sort((a, b) => a.$1.compareTo(b.$1));
  return (
    entries: [
      for (final (path, stat) in found)
        if (stat.type == FileSystemEntityType.directory)
          TreeEntry.folder(path)
        else
          TreeEntry.file(
            path,
            size: stat.size,
            sha256: await _hashOf(File('$base/$path').openRead()),
            // Any of the three execute bits.
            executable: stat.mode & 0x49 != 0,
          ),
    ],
    skipped: skipped,
  );
}

/// [path] without the slashes it ends with, unless it is only slashes.
String withoutTrailingSlashes(String path) {
  var end = path.length;
  while (end > 1 && (path[end - 1] == '/' || path[end - 1] == r'\')) {
    end--;
  }
  return path.substring(0, end);
}

/// What is wrong with [path] as a path within a directory, or null if
/// nothing is: it is never absolute, never climbs out with `..`, and stays
/// within the limits.
String? pathProblem(String path) {
  if (path.isEmpty) return 'an empty path';
  if (utf8.encode(path).length > mostPathBytes) {
    return 'longer than $mostPathBytes bytes';
  }
  final segments = path.split('/');
  if (segments.length > mostDepth) return 'deeper than $mostDepth folders';
  for (final segment in segments) {
    if (segment.isEmpty || segment == '.' || segment == '..') {
      return 'not a plain path';
    }
    if (utf8.encode(segment).length > mostNameBytes) {
      return 'a name longer than $mostNameBytes bytes';
    }
    if (segment.contains(r'\')) return 'a name no folder may hold';
    // Nor control characters, as the name is printed on another device.
    if (segment.codeUnits.any((unit) => unit < 0x20 || unit == 0x7f)) {
      return 'a name with control characters';
    }
  }
  return null;
}

/// [entries] as a manifest to send.
Uint8List encodeManifest(List<TreeEntry> entries) => utf8.encode(
  jsonEncode({
    'version': 0,
    'entries': [
      for (final entry in entries)
        if (entry.isFolder)
          {'path': entry.path, 'folder': true}
        else
          {
            'path': entry.path,
            'size': entry.size,
            'sha256': _hex(entry.sha256!),
            if (entry.executable) 'executable': true,
          },
    ],
  }),
);

/// The entries of [bytes], a manifest another device sent. Throws a
/// [FormatException] unless every path is plain and within the limits,
/// none is listed twice, nothing is both folder and file, and no file is
/// over [fileCap].
List<TreeEntry> decodeManifest(Uint8List bytes, {required int fileCap}) {
  if (bytes.length > mostManifestBytes) {
    throw const FormatException('It is longer than a manifest may be.');
  }
  // Nested no deeper than a manifest is, before it is parsed: a parser
  // follows nesting as deep as it goes, and a member chooses the bytes.
  if (_depthOf(bytes) > 3) {
    throw const FormatException('It isn\'t a manifest: nested too deep.');
  }
  final Object? json;
  try {
    json = jsonDecode(utf8.decode(bytes));
  } on FormatException {
    throw const FormatException('It isn\'t a manifest.');
  }
  if (json is! Map<String, Object?> || json['version'] != 0) {
    throw const FormatException('It isn\'t a version 0 manifest.');
  }
  final list = json['entries'];
  if (list is! List<Object?>) {
    throw const FormatException('It lists no entries.');
  }
  if (list.length > mostEntries) {
    throw const FormatException(
      'It lists more than $mostEntries folders and files.',
    );
  }
  final entries = <TreeEntry>[];
  // In lower case, as some filesystems can't tell Report from report: two
  // such paths would land on one file.
  final folders = <String>{};
  final files = <String>{};
  for (final item in list) {
    if (item is! Map<String, Object?>) {
      throw const FormatException('An entry isn\'t an entry.');
    }
    final path = item['path'];
    if (path is! String) throw const FormatException('An entry has no path.');
    if (pathProblem(path) case final problem?) {
      throw FormatException('${_shown(path)}: $problem');
    }
    final folded = path.toLowerCase();
    if (folders.contains(folded) || files.contains(folded)) {
      throw FormatException(
        '${_shown(path)} is listed twice, or differs from another only in '
        'case.',
      );
    }
    if (item['folder'] == true) {
      folders.add(folded);
      entries.add(TreeEntry.folder(path));
      continue;
    }
    final size = item['size'];
    final sha256 = item['sha256'];
    if (size is! int || size < 0 || size > fileCap) {
      throw FormatException(
        '${_shown(path)} isn\'t a size up to the file cap of $fileCap.',
      );
    }
    if (sha256 is! String || !RegExp(r'^[0-9a-f]{64}$').hasMatch(sha256)) {
      throw FormatException('${_shown(path)} has no SHA-256.');
    }
    files.add(folded);
    entries.add(
      TreeEntry.file(
        path,
        size: size,
        sha256: Uint8List.fromList([
          for (var i = 0; i < 64; i += 2)
            int.parse(sha256.substring(i, i + 2), radix: 16),
        ]),
        executable: item['executable'] == true,
      ),
    );
  }
  // A file can't stand where a folder must: as another path's parent.
  for (final path in [...folders, ...files]) {
    for (var at = path.indexOf('/'); at > 0; at = path.indexOf('/', at + 1)) {
      if (files.contains(path.substring(0, at))) {
        throw FormatException(
          '${_shown(path)} is inside ${_shown(path.substring(0, at))}, a file.',
        );
      }
    }
  }
  return entries;
}

/// [path] cut short to print, since another device chose it.
String _shown(String path) =>
    path.length > 80 ? '${path.substring(0, 80)}...' : path;

Future<Uint8List> _hashOf(Stream<List<int>> bytes) async {
  final sink = Sha256().newHashSink();
  await for (final chunk in bytes) {
    sink.add(chunk);
  }
  sink.close();
  return Uint8List.fromList((await sink.hash()).bytes);
}

String _hex(List<int> bytes) =>
    bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();

/// How deeply the JSON in [bytes] nests, outside its strings: a manifest is
/// an object holding a list of objects, 3.
int _depthOf(Uint8List bytes) {
  var depth = 0;
  var deepest = 0;
  var inString = false;
  var escaped = false;
  for (final byte in bytes) {
    if (inString) {
      if (escaped) {
        escaped = false;
      } else if (byte == 0x5c) {
        escaped = true;
      } else if (byte == 0x22) {
        inString = false;
      }
    } else if (byte == 0x22) {
      inString = true;
    } else if (byte == 0x7b || byte == 0x5b) {
      if (++depth > deepest) deepest = depth;
    } else if (byte == 0x7d || byte == 0x5d) {
      depth--;
    }
  }
  return deepest;
}
