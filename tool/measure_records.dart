// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

// Measures how large crdt_lf's changes and snapshots get for one note at
// BrainFrame's size limit, for docs/design/records-and-files.md. Run it again
// when crdt_lf changes:
//
//   dart run tool/measure_records.dart            # every shape
//   dart run tool/measure_records.dart typed      # one
//
// Each shape runs in its own process, so the memory each reports is its own.
// Compiled, the figures are closer to an app's; "empty" is the baseline:
//
//   dart compile exe tool/measure_records.dart -o /tmp/measure
//   /tmp/measure

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crdt_lf/crdt_lf.dart';

/// BrainFrame's limit on a note: bytes of UTF-8 on disk.
const ceiling = 128 * 1024;

final shapes = <String, void Function(CRDTDocument, CRDTFugueTextHandler)>{
  // Nothing at all: what the process itself takes, to subtract.
  'empty': (_, text) {},
  'ascii': (_, text) => text.insert(0, 'a' * ceiling),
  'accented': (_, text) => text.insert(0, 'é' * (ceiling ~/ 2)),
  'cjk': (_, text) => text.insert(0, '漢' * (ceiling ~/ 3)),
  'emoji': (_, text) => text.insert(0, '😀' * (ceiling ~/ 4)),
  'typed': (_, text) {
    for (var i = 0; i < ceiling; i++) {
      text.insert(i, 'a');
    }
  },
  'scattered': (_, text) {
    final random = Random(1);
    for (var i = 0; i < ceiling; i++) {
      text.insert(random.nextInt(i + 1), 'a');
    }
  },
  'refilled': (_, text) {
    text
      ..insert(0, 'a' * ceiling)
      ..delete(0, ceiling)
      ..insert(0, 'b' * ceiling);
  },
  'replaced-in-one-transaction': (doc, text) {
    text.insert(0, 'a' * ceiling);
    doc.runInTransaction(() {
      text
        ..delete(0, ceiling)
        ..insert(0, 'b' * ceiling);
    });
  },
  'late-counters': (_, text) {
    for (var i = 0; i < 12; i++) {
      text
        ..insert(0, 'a' * ceiling)
        ..delete(0, ceiling);
    }
    text.insert(0, 'b' * ceiling);
  },
};

Future<void> main(List<String> arguments) async {
  if (arguments.isEmpty) {
    for (final shape in shapes.keys) {
      // Compiled, the program runs itself; under `dart run`, the VM runs
      // the script again.
      final compiled = !Platform.resolvedExecutable.endsWith('dart');
      final run = await Process.run(Platform.resolvedExecutable, [
        if (!compiled) ...['run', Platform.script.toFilePath()],
        shape,
      ]);
      stdout.write(run.stdout);
      stderr.write(run.stderr);
    }
    return;
  }
  final shape = shapes[arguments.single];
  if (shape == null) {
    stderr.writeln('Shapes: ${shapes.keys.join(', ')}');
    exitCode = 64;
    return;
  }
  final doc = CRDTDocument(peerId: PeerId.generate());
  final text = CRDTFugueTextHandler(doc, 'text');
  shape(doc, text);
  final sizes = [
    for (final change in doc.exportChanges()) change.toBytes().length,
  ]..sort();
  final snapshot = doc.takeSnapshot(pruneHistory: false).toBytes().length;
  stdout.writeln(
    '${arguments.single}: note ${utf8.encode(text.value).length} B, '
    '${sizes.length} changes, largest ${sizes.isEmpty ? 0 : sizes.last} B, '
    'all ${sizes.fold(0, (a, b) => a + b)} B, snapshot $snapshot B, '
    'memory ${ProcessInfo.maxRss ~/ (1 << 20)} MiB',
  );
}
