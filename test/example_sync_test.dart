// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

@TestOn('linux || mac-os')
@Timeout(Duration(minutes: 2))
library;

// Runs example/sync.dart as two devices on loopback, typing into each as a
// person would, and reads what they print.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';

/// One running demo.
final class Demo {
  Demo._(this.process) {
    process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) {
          lines.add(line);
          _added.add(null);
        });
    process.stderr.transform(utf8.decoder).listen((text) => lines.add(text));
  }

  static Future<Demo> start(String program, List<String> arguments) async =>
      Demo._(
        await Process.start(Platform.resolvedExecutable, [
          program,
          ...arguments,
        ]),
      );

  final Process process;
  final lines = <String>[];
  final _added = StreamController<void>.broadcast();
  var _read = 0;

  void type(String line) => process.stdin.writeln(line);

  /// The first line from here on that [pattern] matches, waiting for it.
  Future<RegExpMatch> waitFor(
    Pattern pattern, {
    Duration time = const Duration(seconds: 30),
  }) async {
    final regex = pattern is RegExp
        ? pattern
        : RegExp(RegExp.escape('$pattern'));
    final deadline = DateTime.now().add(time);
    while (true) {
      for (; _read < lines.length; _read++) {
        if (regex.firstMatch(lines[_read]) case final match?) {
          _read++;
          return match;
        }
      }
      final left = deadline.difference(DateTime.now());
      if (left.isNegative) {
        fail('No line like $pattern. It printed:\n${lines.join('\n')}');
      }
      await _added.stream.first.timeout(left, onTimeout: () {});
    }
  }

  /// The text of the note called [name], as `show` prints it.
  Future<String> showText(String name) async {
    type('show $name');
    final header = await waitFor(RegExp('^$name: \\d+ bytes in (\\d+) line'));
    return [
      for (var i = int.parse(header[1]!); i > 0; i--)
        (await waitFor(RegExp(''))).input,
    ].join('\n');
  }

  Future<void> stop() async {
    process.kill(ProcessSignal.sigint);
    await process.exitCode.timeout(
      const Duration(seconds: 10),
      onTimeout: () {
        process.kill(ProcessSignal.sigkill);
        return -1;
      },
    );
  }
}

void main() {
  late Directory scratch;
  late String program;
  final running = <Demo>[];

  setUpAll(() async {
    scratch = await Directory.systemTemp.createTemp('sync-demo-');
    program = '${scratch.path}/sync.dill';
    final compiled = await Process.run(Platform.resolvedExecutable, [
      'compile',
      'kernel',
      'example/sync.dart',
      '-o',
      program,
    ]);
    expect(compiled.exitCode, 0, reason: '${compiled.stderr}');
  });

  tearDownAll(() => scratch.delete(recursive: true));

  tearDown(() async {
    for (final demo in running) {
      await demo.stop();
    }
    running.clear();
  });

  Future<int> freePort() async {
    final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = socket.port;
    await socket.close();
    return port;
  }

  /// Starts two devices and pairs them: [first] makes the engram.
  Future<(Demo, Demo, int)> pair({
    List<String> first = const [],
    List<String> second = const [],
  }) async {
    final port = await freePort();
    final a = await Demo.start(program, [
      '--out',
      '${scratch.path}/a-${running.length}',
      '--no-discovery',
      '--port',
      '$port',
      ...first,
    ]);
    running.add(a);
    await a.waitFor('Press Enter');
    a.type('');
    final code = (await a.waitFor(RegExp(r'^bfsync0-\S+$')))[0]!;
    final b = await Demo.start(program, [
      '--out',
      '${scratch.path}/b-${running.length}',
      '--no-discovery',
      '--call',
      '127.0.0.1:$port',
      ...second,
    ]);
    running.add(b);
    await b.waitFor('Press Enter');
    b.type(code);
    final reply = (await b.waitFor(RegExp(r'^bfsync0-\S+$')))[0]!;
    a.type(reply);
    await a.waitFor('Online');
    b.type('');
    await a.waitFor('In step');
    await b.waitFor('In step');
    return (a, b, port);
  }

  test(
    'edits cross, a full-size record too, and edits made apart merge',
    () async {
      final (a, b, _) = await pair();
      a.type('note shop milk');
      await b.waitFor(RegExp(r'^← shop: accepted \(checksOut\)'));
      await a.waitFor(RegExp(r'^→ shop: stored there, accepted'));

      a.type('fill big');
      final big = await b.waitFor(
        RegExp(r'^← big: accepted \(checksOut\), (\d+) KiB'),
      );
      // A note's whole limit in one change: nearly 3 MB.
      expect(int.parse(big[1]!), greaterThan(2 * 1024));
      b.type('show big');
      await b.waitFor(RegExp(r'^big: 131072 bytes in 1 line, 2 records$'));

      b.type('offline');
      await b.waitFor('Offline');
      await a.waitFor('Disconnected');
      a.type('note shop eggs');
      await a.waitFor('Not connected');
      b.type('note shop bread');
      await b.waitFor('Offline: it goes');
      b.type('online');
      await a.waitFor('In step');
      await b.waitFor('In step');
      final there = await a.showText('shop');
      expect(there, contains('milk'));
      expect(there, contains('eggs'));
      expect(there, contains('bread'));
      expect(await b.showText('shop'), there);
    },
  );

  test('a note or file over the caps is refused at the sender', () async {
    final (a, b, _) = await pair(
      first: ['--note-limit', '64', '--file-cap', '1000'],
    );
    b.type('note n ${'y' * 70}');
    await b.waitFor(RegExp(r'^Refused before sealing: n would be 70 bytes'));
    final file = File('${scratch.path}/over-cap.bin')
      ..writeAsBytesSync(Uint8List(2000));
    b.type('file ${file.path}');
    await b.waitFor(RegExp(r'^Refused before its first byte'));
    // A full note at the smallest limit, under the longest name, still
    // seals.
    final name = 'n' * 64;
    a.type('fill $name');
    await a.waitFor(RegExp('^$name: fills it with 64 bytes'));
    await b.waitFor(RegExp('^← $name: accepted'));
    await b.waitFor(RegExp('^← $name: accepted'));
  });

  test('a note limit too small to seal a full note is refused', () async {
    final run = await Process.run(Platform.resolvedExecutable, [
      program,
      '--out',
      '${scratch.path}/never',
      '--note-limit',
      '63',
    ]);
    expect(run.exitCode, 64);
    expect(run.stderr, contains('Usage'));
  });

  test(
    'a file arrives, and one stopped midway picks up after a restart',
    () async {
      final state = '${scratch.path}/b.state';
      final (a, b, port) = await pair(second: ['--state', state]);
      final bytes = Uint8List.fromList(
        List.generate(16 << 20, (i) => (i * 2654435761) >> 13 & 0xff),
      );
      final file = File('${scratch.path}/big.bin')..writeAsBytesSync(bytes);
      final empty = File('${scratch.path}/empty.bin')..writeAsBytesSync([]);
      a.type('file ${empty.path}');
      await b.waitFor(
        RegExp(r'^← empty\.bin: arrived, SHA-256 checked, 0 bytes'),
      );
      a.type('file ${file.path}');
      await b.waitFor(RegExp(r'^Fetching big\.bin'));
      // Stopped once its first whole piece is written.
      final out = Directory('${scratch.path}/b-1');
      File? part;
      while (true) {
        part = out
            .listSync()
            .whereType<File>()
            .where((f) => f.path.endsWith('.part'))
            .firstOrNull;
        if (part != null && part.existsSync() && part.lengthSync() >= 65500) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      await b.stop();
      running.remove(b);
      final heldBefore = part.lengthSync();
      expect(heldBefore, lessThan(bytes.length));

      final again = await Demo.start(program, [
        '--out',
        out.path,
        '--no-discovery',
        '--call',
        '127.0.0.1:$port',
        '--state',
        state,
      ]);
      running.add(again);
      await again.waitFor('Back as the same device');
      final picked = await again.waitFor(
        RegExp(r'^Picking up big\.bin at byte (\d+)'),
      );
      expect(int.parse(picked[1]!), greaterThan(0));
      await again.waitFor(
        RegExp(r'^← big\.bin: arrived, SHA-256 checked'),
        time: const Duration(seconds: 60),
      );
      expect(File('${out.path}/big.bin').readAsBytesSync(), bytes);
    },
  );
}
