// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

@TestOn('linux || mac-os')
@Timeout(Duration(minutes: 2))
library;

// Runs example/sync.dart as devices on loopback, typing into each as a
// person would, and reads what they print.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:brainframe_sync/brainframe_sync.dart' show DocumentId, bucketOf;
import 'package:cryptography/dart.dart';
import 'package:test/test.dart';

/// One running demo.
final class Demo {
  Demo._(this.process) {
    process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) {
          // The time each line starts with, taken off to match the rest.
          final stamp = _stamp.firstMatch(line);
          if (stamp != null) stamped++;
          lines.add(stamp == null ? line : line.substring(stamp.end));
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

  static final _stamp = RegExp(r'^\d\d:\d\d:\d\d\.\d{3} ');

  final Process process;
  final lines = <String>[];

  /// How many lines started with the time.
  var stamped = 0;

  /// The writer this device's edits carry, from the reply it printed.
  String? writer;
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

  /// Starts a device called [name] that makes a new engram, listening on
  /// [port] if given.
  Future<Demo> founder(
    String name, {
    int? port,
    List<String> options = const [],
  }) async {
    final demo = await Demo.start(program, [
      '--out',
      '${scratch.path}/$name-${running.length}',
      '--name',
      name,
      '--no-discovery',
      if (port != null) ...['--port', '$port'],
      ...options,
    ]);
    running.add(demo);
    await demo.waitFor('Press Enter');
    demo.type('');
    await demo.waitFor('Online');
    return demo;
  }

  /// Starts a device called [name] and brings it into [by]'s engram: [by]
  /// prints an invite, the new one replies, and [by] lets it in.
  Future<Demo> join(
    Demo by,
    String name, {
    List<String> options = const [],
  }) async {
    by.type('peer');
    final invite = (await by.waitFor(RegExp(r'^bfsync0-\S+$')))[0]!;
    final demo = await Demo.start(program, [
      '--out',
      '${scratch.path}/$name-${running.length}',
      '--name',
      name,
      '--no-discovery',
      ...options,
    ]);
    running.add(demo);
    await demo.waitFor('Press Enter');
    demo.type(invite);
    final reply = (await demo.waitFor(RegExp(r'^bfsync0-\S+$')))[0]!;
    final body = reply.substring('bfsync0-'.length, reply.lastIndexOf('-'));
    demo.writer =
        (jsonDecode(
                  utf8.decode(
                    base64Url.decode(
                      body.padRight((body.length + 3) ~/ 4 * 4, '='),
                    ),
                  ),
                )
                as Map<String, Object?>)['writer']!
            as String;
    by.type('peer $reply');
    await by.waitFor(RegExp('^$name is in'));
    demo.type('');
    return demo;
  }

  /// Starts two devices, a and b, in one engram: a makes it.
  Future<(Demo, Demo, int)> pair({
    List<String> first = const [],
    List<String> second = const [],
  }) async {
    final port = await freePort();
    final a = await founder('a', port: port, options: first);
    final b = await join(
      a,
      'b',
      options: ['--call', '127.0.0.1:$port', ...second],
    );
    await a.waitFor('In step');
    await b.waitFor('In step');
    return (a, b, port);
  }

  test(
    'edits cross, a full-size record too, and edits made apart merge',
    () async {
      final (a, b, _) = await pair();
      a.type('note shop milk');
      await b.waitFor(RegExp(r'^← shop, by a: accepted \(checksOut\)'));
      await a.waitFor(RegExp(r'^→ b, shop: stored there, accepted'));
      expect(a.stamped, greaterThan(0));

      a.type('fill big');
      final big = await b.waitFor(
        RegExp(r'^← big, by a: accepted \(checksOut\), (\d+) KiB'),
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
    await b.waitFor(RegExp('^← $name, by a: accepted'));
    await b.waitFor(RegExp('^← $name, by a: accepted'));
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
        RegExp(r'^← empty\.bin, from a: arrived, SHA-256 checked, 0 bytes'),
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
      await again.waitFor('Back as b, the same device');
      final picked = await again.waitFor(
        RegExp(r'^Picking up big\.bin from a at byte (\d+)'),
      );
      expect(int.parse(picked[1]!), greaterThan(0));
      await again.waitFor(
        RegExp(r'^← big\.bin, from a: arrived, SHA-256 checked'),
        time: const Duration(seconds: 60),
      );
      expect(File('${out.path}/big.bin').readAsBytesSync(), bytes);
    },
  );

  test('a device that joins through another learns the rest, and edits and '
      'files pass through the one in the middle', () async {
    // a - b - c: b calls a, c calls b, and a and c never meet.
    final aPort = await freePort();
    final bPort = await freePort();
    final a = await founder('a', port: aPort);
    final b = await join(
      a,
      'b',
      options: ['--port', '$bPort', '--call', '127.0.0.1:$aPort'],
    );
    await b.waitFor('In step with a');
    // A note c reaches, catching up from b, before b's devices note: c takes
    // a's record in it only if b's devices note, offered first, named a.
    final early = _earlierThan('$_devicesOf${b.writer}');
    a.type('note $early first');
    await b.waitFor(RegExp('^← $early, by a: accepted'));
    a.type('note shop milk');
    await b.waitFor(RegExp(r'^← shop, by a: accepted'));
    final file = File('${scratch.path}/passed.bin')
      ..writeAsBytesSync(List.generate(200000, (i) => i * 7 & 0xff));
    a.type('file ${file.path}');
    await b.waitFor(RegExp(r'^← passed\.bin, from a: arrived'));

    final c = await join(b, 'c', options: ['--call', '127.0.0.1:$bPort']);
    // c knew only b, and learns a from b's devices note.
    await c.waitFor('Knows a now');
    await c.waitFor(RegExp('^← $early, by a: accepted'));
    await c.waitFor(RegExp(r'^← shop, by a: accepted'));
    await a.waitFor('Knows c now');
    await c.waitFor(
      RegExp(r'^← passed\.bin, from b: arrived, SHA-256 checked'),
    );

    c.type('note shop eggs');
    await a.waitFor(RegExp(r'^← shop, by c: accepted'));
    await b.waitFor(RegExp(r'^→ a, shop: stored there, .*passed on'));
    final there = await a.showText('shop');
    expect(there, 'milk\neggs');
    expect(await c.showText('shop'), there);
    expect(a.lines.where((l) => l.startsWith('Connected to c')), isEmpty);

    c.type('devices');
    await c.waitFor('  c: this device');
    expect(
      {
        (await c.waitFor(RegExp(''))).input,
        (await c.waitFor(RegExp(''))).input,
      },
      {'  a', '  b: connected'},
    );

    // A reply already let in, or this device's own, is refused.
    b.type('peer');
    final invite = (await b.waitFor(RegExp(r'^bfsync0-\S+$')))[0]!;
    a.type('peer $invite');
    await a.waitFor('That isn\'t a reply');
  });

  test('four devices that all call each other sync at once, and all connect '
      'within a minute', () async {
    // Each at its own loopback address, as rounds of calls to one address
    // wait 30 seconds between them, whatever the port.
    final ports = [for (var i = 0; i < 4; i++) await freePort()];
    List<String> at(int n) => [
      '--port',
      '${ports[n]}',
      for (var i = 0; i < n; i++) ...['--call', '127.0.0.${i + 1}:${ports[i]}'],
    ];
    final a = await founder('a', port: ports[0]);
    final b = await join(a, 'b', options: at(1));
    await b.waitFor('In step with a');
    final c = await join(b, 'c', options: at(2));
    await c.waitFor('In step with b');
    final d = await join(a, 'd', options: at(3));
    await d.waitFor('In step with a');

    d.type('note shop milk');
    for (final other in [a, b, c]) {
      await other.waitFor(RegExp(r'^← shop, by d: accepted'));
    }
    for (final (demo, others) in [
      (a, 'bcd'),
      (b, 'acd'),
      (c, 'abd'),
      (d, 'abc'),
    ]) {
      for (final other in others.split('')) {
        if (demo.lines.any((l) => l.startsWith('Connected to $other,'))) {
          continue;
        }
        await demo.waitFor(
          RegExp('^Connected to $other,'),
          time: const Duration(seconds: 60),
        );
      }
    }
    for (final demo in [a, b, c, d]) {
      expect(await demo.showText('shop'), 'milk');
    }
  }, testOn: 'linux');

  test('an engram holds at most 32 devices', () async {
    // A state file naming 31 other devices, made up.
    String hex(int length, int seed) => [
      for (var i = 0; i < length; i++)
        ((seed * 31 + i * 17) & 0xff).toRadixString(16).padLeft(2, '0'),
    ].join();
    String writer(int n) =>
        '${hex(4, n)}-${hex(2, n + 1)}-4${hex(2, n + 2).substring(1)}-'
        '8${hex(2, n + 3).substring(1)}-${hex(6, n + 4)}';
    final state = File('${scratch.path}/full.state')
      ..writeAsStringSync(
        jsonEncode({
          'version': 1,
          'connection': hex(32, 1000),
          'signing': hex(32, 1001),
          'writer': writer(1002),
          'name': 'full',
          'pairing': {
            'engram': hex(16, 1003),
            'keyId': hex(16, 1004),
            'secret': hex(32, 1005),
            'noteLimit': 4096,
            'fileCap': 0,
            'devices': [
              for (var n = 0; n < 31; n++)
                {
                  'connection': hex(32, n),
                  'signing': hex(32, n + 100),
                  'writer': writer(n + 200),
                  'name': 'd$n',
                },
            ],
          },
        }),
      );
    final full = await Demo.start(program, [
      '--out',
      '${scratch.path}/full',
      '--no-discovery',
      '--state',
      state.path,
    ]);
    running.add(full);
    await full.waitFor('Back as full');
    full.type('peer');
    await full.waitFor('The engram has 32 devices already');
  });
}

const _devicesOf = 'devices of ';

/// The note the demo calls [name].
DocumentId _idOf(String name) => DocumentId(
  const DartSha256()
      .hashSync(utf8.encode('brainframe-sync demo note\u0000$name'))
      .bytes
      .sublist(0, DocumentId.length),
);

/// A note name that catch-up reaches before [name]'s: in an earlier bucket,
/// or earlier in the same one.
String _earlierThan(String name) {
  final target = _idOf(name);
  for (var i = 0; ; i++) {
    final id = _idOf('early$i');
    final bucket = bucketOf(id);
    if (bucket < bucketOf(target) ||
        (bucket == bucketOf(target) && id.compareTo(target) < 0)) {
      return 'early$i';
    }
  }
}
