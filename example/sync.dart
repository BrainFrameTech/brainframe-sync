// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

// Devices sync made-up notes and files. Run it on each, with its own folder
// for the files it receives and a short name to tell it by:
//
//   dart run example/sync.dart --out received-a --name a
//   dart run example/sync.dart --out received-b --name b
//
// Press Enter on the first: it makes a new engram. To bring in another
// device, type "peer" on any device already in it, which prints an invite.
// Paste that into the new one, which prints a reply; type "peer " and paste
// the reply on the inviting device, then press Enter on the new one. Bring in
// as many as 32 this way. The inviting device lists the new one in a note
// of its own, "devices of <its writer>", which syncs to the rest, so every
// device learns every other. The invite carries the engram's key, which is
// fine only because the notes are made up: it stands in for joining.
//
// Then type, on any:
//
//   note <name> <text>   adds a line to a note, held only in memory
//   fill <name>          fills a note to the note limit: one full-size record
//   file <path>          shares a file; the others fetch it
//   directory <path>     shares a directory as it stands now: its folders,
//                        empty ones too, and its files, each marked
//                        executable if it was; links are skipped
//   show <name>          prints a note as this device has it
//   list                 lists the notes this device holds
//   peer                 prints an invite for a new device
//   peer <reply>         lets in the device that printed the reply
//   devices              lists the devices this one knows
//   name <name>          renames this device, on every device
//   call <host>:<port>   calls a device at that address too
//   offline, online      leaves the network and comes back, notes kept
//   quit                 stops; so does Ctrl+C
//
// Each line starts with the time, to the millisecond, so how long something
// took to cross reads from two devices' lines, roughly: their clocks differ a
// little, and printing takes time too.
//
// A device passes on what it receives, so devices that never meet still sync
// through one that meets both.
//
// The first device sets the engram's caps, with --note-limit (bytes of a
// note, from 64 to 131072) and --file-cap (bytes of a file); the invite
// carries them, since every device of an engram must have the same. A note
// or file over them is refused before anything is sent. A devices note
// takes about 190 bytes for each device: past what the note limit holds, no
// more can join, and at the smallest limits only two can be in the engram.
//
// With --state <file>, a device keeps its keys, its name and the devices it
// knows there (never the notes), and comes back as the same device when run
// again: it catches up its notes from the others, and a file it was fetching
// picks up where it stopped. The file holds the engram key; delete it when
// done.
//
// Without discovery, as between networks, give a device a fixed port and the
// others its address, with --call as many times as needed, as for
// connect.dart:
//
//   dart run example/sync.dart --out a --name a --port 7400 --no-discovery
//   dart run example/sync.dart --out b --name b --call 192.0.2.7:7400 \
//       --no-discovery
//
// Many devices on one machine connect faster if each is called at its own
// loopback address, as Linux answers at every 127.x.x.x: rounds of calls to
// one address wait 30 seconds between them, whatever the port.
//
//   dart run example/sync.dart --out a --name a --port 7400 --no-discovery
//   dart run example/sync.dart --out b --name b --port 7401 --no-discovery \
//       --call 127.0.0.1:7400
//   dart run example/sync.dart --out c --name c --port 7402 --no-discovery \
//       --call 127.0.0.1:7400 --call 127.0.0.2:7401
//
// A new device connects to the one that let it in at once, and to the rest
// within about 30 seconds; what they write reaches it through the first
// meanwhile.
//
// It plays the app: it merges edits with crdt_lf, which the package itself
// never does, and keeps files on disk, which the package never touches.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:brainframe_sync/brainframe_sync.dart';
import 'package:crdt_lf/crdt_lf.dart'
    show CRDTDocument, CRDTFugueTextHandler, CRDTMapHandler;
import 'package:cryptography/cryptography.dart' show Sha256;
import 'package:cryptography/dart.dart';

import 'directory_manifest.dart';

const _usage =
    'Usage: sync.dart --out <folder> [--name <name>] [--state <file>] '
    '[--note-limit <bytes>] [--file-cap <bytes>] [--port <port>] '
    '[--call <host>:<port>]... [--no-discovery]';

Future<void> main(List<String> arguments) async {
  final options = _Options.parse(arguments);
  if (options == null) {
    stderr.writeln(_usage);
    exitCode = 64;
    return;
  }
  final lines = StreamIterator(
    stdin.transform(utf8.decoder).transform(const LineSplitter()),
  );
  final _State state;
  try {
    state = await _State.load(options.state, options.name);
  } on FormatException catch (error) {
    stderr.writeln('Can\'t read ${options.state}: ${error.message}');
    exitCode = 1;
    return;
  }
  final restarted = state.pairing != null;
  if (restarted) {
    _say('Back as ${state.name}, the same device, from ${options.state}.');
    if (options.name case final name? when name != state.name) {
      _say('Its name came with its state; --name is ignored.');
    }
    if (options.limitsGiven) {
      _say(
        'The engram\'s caps came with its code; --note-limit and '
        '--file-cap are ignored.',
      );
    }
  } else {
    final pairing = await _pair(state, options, lines);
    if (pairing == null) return;
    state.pairing = pairing;
    if (options.state case final path?) await state.save(path);
  }

  final device = await _Device.start(state, options, inStep: !restarted);
  unawaited(
    ProcessSignal.sigint.watch().first.then((_) async {
      await device.close().timeout(
        const Duration(seconds: 2),
        onTimeout: () {},
      );
      exit(0);
    }),
  );
  await device.online();
  _say('Type "help" for the commands.');

  while (await lines.moveNext()) {
    final line = lines.current.trim();
    final space = line.indexOf(' ');
    final command = space < 0 ? line : line.substring(0, space);
    final rest = space < 0 ? '' : line.substring(space + 1).trim();
    try {
      await _run(device, state, command, rest);
    } on Object catch (error) {
      // What other devices sent may make a command fail; the device stays.
      _say('That failed: $error');
    }
  }
  await device.close();
  exit(0);
}

/// Runs [command], with the [rest] of its line.
Future<void> _run(
  _Device device,
  _State state,
  String command,
  String rest,
) async {
  switch (command) {
    case '':
      break;
    case 'note' when rest.contains(' '):
      final at = rest.indexOf(' ');
      await device.write(rest.substring(0, at), rest.substring(at + 1).trim());
    case 'fill' when rest.isNotEmpty:
      await device.fill(rest);
    case 'file' when rest.isNotEmpty:
      await device.share(rest);
    case 'directory' when rest.isNotEmpty:
      await device.shareDirectory(rest);
    case 'show' when rest.isNotEmpty:
      device.show(rest);
    case 'list':
      device.list();
    case 'peer' when rest.isEmpty:
      device.invite();
    case 'peer':
      await device.admit(rest);
    case 'devices':
      device.listDevices();
    case 'name' when rest.isEmpty:
      _say('This device is called ${state.name}.');
    case 'name':
      await device.rename(rest);
    case 'call' when rest.isNotEmpty:
      device.call(rest);
    case 'offline':
      await device.offline();
    case 'online':
      await device.online();
    case 'quit':
      await device.close();
      exit(0);
    case 'help':
      _say(_help);
    default:
      _say('Not a command. Type "help" for the commands.');
  }
}

const _help = '''
  note <name> <text>   adds a line to a note
  fill <name>          fills a note to the note limit
  file <path>          shares a file
  directory <path>     shares a directory, as it stands now
  show <name>          prints a note as this device has it
  list                 lists the notes this device holds
  peer                 prints an invite for a new device
  peer <reply>         lets in the device that printed the reply
  devices              lists the devices this one knows
  name <name>          renames this device, on every device
  call <host>:<port>   calls a device at that address too
  offline, online      leaves the network and comes back
  quit                 stops''';

/// [line] with every control character but a line break shown as `?`, as
/// much of what is printed comes from other devices: a name or a note's text
/// could otherwise work the terminal.
String _printable(String line) => line.replaceAll(
  // Controls, and the format characters that reorder or hide text.
  RegExp(
    '[\u0000-\u0009\u000b-\u001f\u007f-\u009f\u061c\u200b-\u200f'
    '\u2028-\u202e\u2060-\u2069\ufeff]',
  ),
  '?',
);

/// Prints [line] after the time, to the millisecond.
void _say(String line) {
  final now = DateTime.now();
  String two(int n) => '$n'.padLeft(2, '0');
  stdout.writeln(
    '${two(now.hour)}:${two(now.minute)}:${two(now.second)}.'
    '${'${now.millisecond}'.padLeft(3, '0')} '
    // Each line after the first indented past the time, so nothing another
    // device named can pass for a line of its own.
    '${_printable(line).replaceAll('\n', '\n${' ' * 13}')}',
  );
}

/// Prints [line] as it is, without the time: a code to copy, or a note's
/// text.
void _sayPlain(String line) => stdout.writeln(_printable(line));

/// What the command line asked for.
final class _Options {
  _Options({
    required this.out,
    required this.name,
    required this.state,
    required this.noteLimit,
    required this.fileCap,
    required this.limitsGiven,
    required this.port,
    required this.calls,
    required this.discovery,
  });

  final String out;
  final String? name;
  final String? state;
  final int noteLimit;
  final int fileCap;
  final bool limitsGiven;
  final int port;
  final List<(String, int)> calls;
  final bool discovery;

  /// Reads [arguments], or gives null if they make no sense.
  static _Options? parse(List<String> arguments) {
    String? out;
    String? name;
    String? state;
    var noteLimit = EngramLimits.mostNoteLimit;
    var fileCap = 1 << 30;
    var limitsGiven = false;
    var port = 0;
    final calls = <(String, int)>[];
    var discovery = true;
    int? number(String text, int least, int most) {
      final given = int.tryParse(text);
      return given == null || given < least || given > most ? null : given;
    }

    for (var i = 0; i < arguments.length; i++) {
      final more = i + 1 < arguments.length;
      switch (arguments[i]) {
        case '--no-discovery':
          discovery = false;
        case '--out' when more:
          out = arguments[++i];
        case '--name' when more:
          name = arguments[++i];
          if (!_nameShape.hasMatch(name)) return null;
        case '--state' when more:
          state = arguments[++i];
        case '--note-limit' when more:
          final given = number(
            arguments[++i],
            EngramLimits.leastNoteLimit,
            EngramLimits.mostNoteLimit,
          );
          if (given == null) return null;
          noteLimit = given;
          limitsGiven = true;
        case '--file-cap' when more:
          final given = number(arguments[++i], 0, 1 << 50);
          if (given == null) return null;
          fileCap = given;
          limitsGiven = true;
        case '--port' when more:
          final given = number(arguments[++i], 0, 65535);
          if (given == null) return null;
          port = given;
        case '--call' when more:
          final given = _address(arguments[++i]);
          if (given == null || calls.length >= 16) return null;
          calls.add(given);
        default:
          return null;
      }
    }
    if (out == null) return null;
    return _Options(
      out: out,
      name: name,
      state: state,
      noteLimit: noteLimit,
      fileCap: fileCap,
      limitsGiven: limitsGiven,
      port: port,
      calls: calls,
      discovery: discovery,
    );
  }
}

/// [text] as a host and port, as in 192.0.2.7:7400 or [2001:db8::1]:7400, or
/// null.
(String, int)? _address(String text) {
  final colon = text.lastIndexOf(':');
  if (colon < 1) return null;
  final host = text.substring(0, colon);
  final port = int.tryParse(text.substring(colon + 1));
  if (port == null || port < 1 || port > 65535) return null;
  return (
    host.startsWith('[') && host.endsWith(']')
        ? host.substring(1, host.length - 1)
        : host,
    port,
  );
}

// --- Who is who ---

/// The most devices an engram holds here, this one too: the connections one
/// device keeps at once (ConnectionLimits.defaultPlaces).
const _mostDevices = 32;

/// What a name may be: short, and safe to print.
final _nameShape = RegExp(r'^[A-Za-z0-9_-]{1,16}$');

/// A device of the engram: how it connects, signs, and writes edits, and the
/// name it goes by.
typedef _Other = ({
  ConnectionKey connection,
  SigningKey signing,
  PeerId writer,
  String name,
});

/// The engram, and the other devices in it this one knows.
typedef _Pairing = ({
  EnsembleId engram,
  EngramKey key,
  EngramLimits limits,
  List<_Other> devices,
});

/// This device's keys, name and engram: what --state keeps.
final class _State {
  _State._(
    this.connectionSeed,
    this.signingSeed,
    this.writer,
    this.name,
    this.pairing,
  );

  /// Reads [path], if given and there, or makes a new device, called [name]
  /// if given.
  static Future<_State> load(String? path, String? name) async {
    final file = path == null ? null : File(path);
    if (file == null || !await file.exists()) {
      final writer = PeerId.generate();
      return _State._(
        _random(32),
        _random(32),
        writer,
        name ?? writer.toString().substring(0, 6),
        null,
      );
    }
    if (await file.length() > 16 * 1024) {
      throw const FormatException('It is too long for a state file.');
    }
    final Object? json;
    try {
      json = jsonDecode(await file.readAsString());
    } on FormatException {
      throw const FormatException('It isn\'t a state file.');
    }
    if (json is! Map<String, Object?> || json['version'] != 1) {
      throw const FormatException('It isn\'t a version 1 state file.');
    }
    final pairing = json['pairing'];
    return _State._(
      _hexField(json, 'connection', 32),
      _hexField(json, 'signing', 32),
      _peerField(json, 'writer'),
      _nameField(json),
      pairing is Map<String, Object?> ? _pairingFrom(pairing) : null,
    );
  }

  final Uint8List connectionSeed;
  final Uint8List signingSeed;
  final PeerId writer;

  /// What the device goes by: "name" changes it.
  String name;
  _Pairing? pairing;

  Future<void> save(String path) async {
    final pairing = this.pairing!;
    await File(path).writeAsString(
      jsonEncode({
        'version': 1,
        'connection': _hex(connectionSeed),
        'signing': _hex(signingSeed),
        'writer': writer.toString(),
        'name': name,
        'pairing': {
          'engram': _hex(pairing.engram.bytes),
          'keyId': _hex(pairing.key.id.bytes),
          'secret': _hex(pairing.key.secret),
          'noteLimit': pairing.limits.noteLimit,
          'fileCap': pairing.limits.fileCap,
          'devices': [for (final other in pairing.devices) _fieldsOf(other)],
        },
      }),
    );
  }

  static _Pairing _pairingFrom(Map<String, Object?> json) {
    final devices = json['devices'];
    if (devices is! List<Object?> || devices.length >= _mostDevices) {
      throw const FormatException('Its devices aren\'t a list it can hold.');
    }
    return (
      engram: EnsembleId(_hexField(json, 'engram', 16)),
      key: EngramKey(
        KeyId(_hexField(json, 'keyId', KeyId.length)),
        _hexField(json, 'secret', 32),
      ),
      limits: _limitsFrom(json),
      devices: [
        for (final other in devices)
          if (other is Map<String, Object?>)
            _otherFrom(other)
          else
            throw const FormatException('Its devices aren\'t devices.'),
      ],
    );
  }
}

/// [other] as the fields of a code or the state file.
Map<String, Object?> _fieldsOf(_Other other) => {
  'connection': other.connection.toString(),
  'signing': _hex(other.signing.bytes),
  'writer': other.writer.toString(),
  'name': other.name,
};

/// Makes a new engram, or joins one from an invite another device printed.
/// Null if input ends first.
Future<_Pairing?> _pair(
  _State me,
  _Options options,
  StreamIterator<String> lines,
) async {
  final connection = await ConnectionKeyPair.fromPrivateKey(me.connectionSeed);
  final signing = await SigningKeyPair.fromSeed(me.signingSeed);
  _say(
    'This is ${me.name}. Press Enter to make a new engram on it, or paste an '
    'invite that "peer" printed on a device in one:',
  );
  if (!await lines.moveNext()) return null;
  var line = lines.current.trim();

  if (line.isEmpty) {
    final limits = EngramLimits(
      noteLimit: options.noteLimit,
      fileCap: options.fileCap,
    );
    _say(
      'A new engram, with a note limit of ${limits.noteLimit} bytes and a '
      'file cap of ${limits.fileCap} bytes. Type "peer" to invite another '
      'device.',
    );
    return (
      engram: EnsembleId(_random(16)),
      key: EngramKey(KeyId(_random(KeyId.length)), _random(32)),
      limits: limits,
      devices: <_Other>[],
    );
  }

  while (true) {
    try {
      final code = _decodeCode(line);
      if (code['kind'] != 'invite') {
        throw const FormatException('That is a reply, not an invite.');
      }
      final other = _otherFrom(code);
      if (other.connection == connection.publicKey) {
        throw const FormatException('That is this device\'s own invite.');
      }
      final pairing = (
        engram: EnsembleId(_hexField(code, 'engram', 16)),
        key: EngramKey(
          KeyId(_hexField(code, 'keyId', KeyId.length)),
          _hexField(code, 'secret', 32),
        ),
        limits: _limitsFrom(code),
        devices: [other],
      );
      if (options.limitsGiven) {
        _say(
          'The engram\'s caps come with its invite; --note-limit and '
          '--file-cap are ignored.',
        );
      }
      _say('On ${other.name}, type "peer " and paste this reply:');
      _sayPlain(
        _encodeCode({
          'kind': 'reply',
          'engram': _hex(pairing.engram.bytes),
          ..._fieldsOf((
            connection: connection.publicKey,
            signing: signing.publicKey,
            writer: me.writer,
            name: me.name,
          )),
        }),
      );
      _say('Then press Enter here.');
      if (!await lines.moveNext()) return null;
      return pairing;
    } on FormatException catch (error) {
      _say('${error.message} Try again:');
    }
    if (!await lines.moveNext()) return null;
    line = lines.current.trim();
  }
}

const _codeStart = 'bfsync0-';

/// [fields] as one line to paste, with a checksum against typos.
String _encodeCode(Map<String, Object?> fields) {
  final body = utf8.encode(jsonEncode(fields));
  final check = const DartSha256().hashSync(body).bytes.sublist(0, 4);
  return '$_codeStart${base64Url.encode(body).replaceAll('=', '')}'
      '-${_hex(check)}';
}

/// The fields of [text], a code from [_encodeCode].
Map<String, Object?> _decodeCode(String text) {
  final code = text.trim();
  if (code.length > 2048 || !code.startsWith(_codeStart)) {
    throw const FormatException('That isn\'t a code from this demo.');
  }
  final dash = code.lastIndexOf('-');
  if (dash <= _codeStart.length) {
    throw const FormatException('That code is cut short.');
  }
  try {
    final encoded = code.substring(_codeStart.length, dash);
    final body = base64Url.decode(
      encoded.padRight((encoded.length + 3) ~/ 4 * 4, '='),
    );
    final check = const DartSha256().hashSync(body).bytes.sublist(0, 4);
    if (_hex(check) != code.substring(dash + 1)) {
      throw const FormatException('That code has a typo in it.');
    }
    final json = jsonDecode(utf8.decode(body));
    if (json is! Map<String, Object?>) throw const FormatException();
    return json;
  } on FormatException catch (error) {
    throw FormatException(
      error.message.isEmpty ? 'That code doesn\'t read.' : error.message,
    );
  }
}

_Other _otherFrom(Map<String, Object?> json) => (
  connection: ConnectionKey(_hexField(json, 'connection', 32)),
  signing: SigningKey(_hexField(json, 'signing', SigningKey.length)),
  writer: _peerField(json, 'writer'),
  name: _nameField(json),
);

String _nameField(Map<String, Object?> json) {
  final name = json['name'];
  if (name is! String || !_nameShape.hasMatch(name)) {
    throw const FormatException('Its name isn\'t a name.');
  }
  return name;
}

EngramLimits _limitsFrom(Map<String, Object?> json) {
  final noteLimit = json['noteLimit'];
  final fileCap = json['fileCap'];
  if (noteLimit is! int ||
      fileCap is! int ||
      noteLimit < EngramLimits.leastNoteLimit ||
      noteLimit > EngramLimits.mostNoteLimit ||
      fileCap < 0) {
    throw const FormatException('Its caps aren\'t ones an engram can have.');
  }
  return EngramLimits(noteLimit: noteLimit, fileCap: fileCap);
}

Uint8List _hexField(Map<String, Object?> json, String name, int length) {
  final text = json[name];
  if (text is! String ||
      text.length != length * 2 ||
      !RegExp(r'^[0-9a-f]+$').hasMatch(text)) {
    throw FormatException('Its $name isn\'t $length bytes.');
  }
  return Uint8List.fromList([
    for (var i = 0; i < text.length; i += 2)
      int.parse(text.substring(i, i + 2), radix: 16),
  ]);
}

PeerId _peerField(Map<String, Object?> json, String name) {
  final text = json[name];
  if (text is! String || text.length > 64) {
    throw FormatException('Its $name isn\'t a writer.');
  }
  try {
    return PeerId.parse(text);
  } catch (_) {
    throw FormatException('Its $name isn\'t a writer.');
  }
}

// --- Notes ---

/// A record this device holds.
final class _Held {
  _Held(this.hash, this.bytes, this.dependencies, {required this.merged});

  final RecordHash hash;
  final Uint8List bytes;
  final List<Dependency> dependencies;

  /// Whether its change is in the note. Only these count as accepted: one
  /// whose dependencies aren't all merged yet waits.
  bool merged;
}

/// A made-up note, as this device has it.
final class _Note {
  _Note(this.id, PeerId writer)
    : doc = CRDTDocument(
        peerId: writer,
        documentId: id.toUlid(),
        initialClock: HybridLogicalClock.now(),
      ) {
    meta = CRDTMapHandler<String>(doc, 'meta');
    text = CRDTFugueTextHandler(doc, 'text');
  }

  final DocumentId id;
  final CRDTDocument doc;
  late final CRDTMapHandler<String> meta;
  late final CRDTFugueTextHandler text;
  final records = <OperationId, _Held>{};

  /// Changes held but not yet merged, waiting on what they build on.
  final waiting = <Change>[];

  String get label => meta.value['name'] ?? id.toUlid();

  /// Whether its name and text can be read. A change can be a well-formed
  /// record and still hold an operation the handlers can't read, and then
  /// every read of the note would fail.
  bool get readable {
    try {
      meta.value;
      text.value;
      return true;
    } on Object {
      return false;
    }
  }

  Iterable<MapEntry<OperationId, _Held>> get merged =>
      records.entries.where((e) => e.value.merged);

  /// Merges each waiting change whose dependencies are in, until none is
  /// left that can be. Gives the edits merged.
  List<OperationId> mergeWaiting() {
    final merged = <OperationId>[];
    var more = true;
    while (more) {
      more = false;
      for (final change in [...waiting]) {
        if (doc.importChanges([change]) == 1) {
          waiting.remove(change);
          records[change.id]!.merged = true;
          merged.add(change.id);
          more = true;
        }
      }
    }
    return merged;
  }
}

/// The note called [name]: every device finds the same one by name.
DocumentId _idOf(String name) => DocumentId(
  const DartSha256()
      .hashSync(utf8.encode('brainframe-sync demo note\u0000$name'))
      .bytes
      .sublist(0, DocumentId.length),
);

/// The note that lists the files shared.
final _filesNote = _idOf('files');

/// What each device's devices note is called, after its writer: the note
/// that lists every device it knows, so the others learn them. Only that
/// device writes it, so any device that knows it can merge it whole.
const _devicesOf = 'devices of ';

/// A device as the devices note lists it.
final _deviceLine = RegExp(
  r'^device ([0-9a-f]{64}) ([0-9a-f]{64}) (\S{1,64}) ([A-Za-z0-9_-]{1,16})$',
);

String _lineOf(_Other device) =>
    'device ${device.connection} ${_hex(device.signing.bytes)} '
    '${device.writer} ${device.name}';

/// An offer waiting to go on one session.
typedef _Outgoing = ({_Note note, List<OfferEntry> entries, bool passingOn});

/// What a file to fetch is.
enum _Kind {
  /// Shared alone, with "file".
  file,

  /// The manifest of a directory shared with "directory".
  manifest,

  /// A file in such a directory.
  member,
}

/// A file to fetch: listed in the files note, or in a directory's manifest.
typedef _FileRef = ({
  Uint8List sha256,
  String hex,
  int size,
  PeerId sharer,

  /// Its name, or a directory's file's path within it.
  String name,
  _Kind kind,

  /// The directory a member is in.
  _Tree? tree,
});

/// What [file] is kept by in the queue: a directory's file by the directory
/// too, as two may hold the same.
String _keyOf(_FileRef file) =>
    file.tree == null ? file.hex : '${file.tree!.hex}/${file.hex}';

/// [file] as printed.
String _shownAs(_FileRef file) => switch (file.kind) {
  _Kind.file => file.name,
  _Kind.manifest => 'manifest of directory ${file.name}',
  _Kind.member => '${file.tree!.name}/${file.name}',
};

final _fileLine = RegExp(
  r'^(file|directory) ([0-9a-f]{64}) (\d{1,16}) (\S{1,64}) (\S+)$',
);

/// A directory being fetched.
final class _Tree {
  _Tree(this.hex, this.name, this.root, this.from, this.sharer);

  /// Its manifest's SHA-256.
  final String hex;
  final String name;
  final Directory root;
  final String from;
  final PeerId sharer;
  var files = 0;
  var folders = 0;
  var bytes = 0;

  /// Where each file goes, by its SHA-256: one or more paths.
  final places = <String, List<TreeEntry>>{};

  /// The SHA-256 of each file still to fetch.
  final pending = <String>{};
  var filesDone = 0;
  var bytesDone = 0;
  var failed = 0;
  var shown = 0;

  /// Rounds in a row that found no device to send the next file, and the
  /// timer for the next round.
  var waits = 0;
  Timer? retry;

  bool get complete => filesDone + failed == files;
}

/// The most directories unpacked at once: each holds its manifest's
/// entries, up to [mostEntries].
const _mostTrees = 2;

/// The most bytes of records received that a device holds, all in memory:
/// past it, a record is refused as not saved.
const _mostHeldBytes = 256 * 1024 * 1024;

/// The most notes a device holds, and changes held waiting on others.
const _mostNotes = 4096;
const _mostWaiting = 4096;

/// The most files remembered as done or asked about: past it, the oldest
/// are forgotten, and at worst asked for again.
const _mostRemembered = 4096;

// --- The app ---

/// This device: its notes and files, in memory and in --out, and its part
/// in sync.
final class _Device implements RecordPolicy, RecordStore, NoteIndex, FileStore {
  _Device._(
    this._state,
    this._options,
    this._connection,
    this._signing, {
    required this._inStep,
  }) {
    _devicesNotes[_idOf('$_devicesOf${_state.writer}')] = _state.writer;
    for (final other in _pairing.devices) {
      _known[other.writer] = other;
      _devicesNotes[_idOf('$_devicesOf${other.writer}')] = other.writer;
    }
    _checker = RecordChecker(policy: this, onAppError: _appFailed);
  }

  static Future<_Device> start(
    _State state,
    _Options options, {
    required bool inStep,
  }) async => _Device._(
    state,
    options,
    await ConnectionKeyPair.fromPrivateKey(state.connectionSeed),
    await SigningKeyPair.fromSeed(state.signingSeed),
    inStep: inStep,
  );

  final _State _state;
  final _Options _options;
  final ConnectionKeyPair _connection;
  final SigningKeyPair _signing;
  late final RecordChecker _checker;
  final _budget = RecordBudget();
  final _notes = <DocumentId, _Note>{};

  /// Each session open, with its connection and the name of the device.
  final _sessions = <RecordSession, ({Connection connection, String name})>{};
  SyncPeer? _peer;

  /// The other devices this one knows, by the writer in their edits.
  final _known = <PeerId, _Other>{};

  /// Each known device's devices note, this one's too, and whose it is. Found
  /// by its ID, never its name, which any writer of the note could set.
  final _devicesNotes = <DocumentId, PeerId>{};

  /// Writers whose records were turned away because this device didn't know
  /// them yet: once it does, it catches up again to take those records.
  final _missed = <PeerId>{};

  /// False after a restart until it has caught up: an edit made before then
  /// wouldn't build on what this device wrote before it stopped.
  bool _inStep;

  _Pairing get _pairing => _state.pairing!;
  EnsembleId get _engram => _pairing.engram;
  EngramKey get _key => _pairing.key;
  EngramLimits get _limits => _pairing.limits;

  // --- The network ---

  Future<void> online() async {
    if (_peer != null) {
      _say('Already online.');
      return;
    }
    final SyncPeer peer;
    try {
      peer = await SyncPeer.start(
        engrams: () => [(ensemble: _engram, key: _connection)],
        policy: _Members(this),
        discovery: _options.discovery ? MdnsDiscovery() : null,
        onConnection: _connected,
        onAppError: _appFailed,
        onDiscoveryError: (error) => _say('Discovery: $error'),
        port: _options.port,
      );
    } on SocketException catch (error) {
      _say('Can\'t listen: ${error.message}');
      return;
    }
    _peer = peer;
    for (final (host, port) in [..._options.calls, ..._calls]) {
      _callAt(peer, host, port);
    }
    _say(
      'Online as ${_state.name}, listening on port ${peer.port}, and looking '
      'for ${_known.isEmpty ? 'devices to invite' : 'the others'}...',
    );
  }

  /// Addresses given by "call", kept across "offline" and "online".
  final _calls = <(String, int)>[];

  void call(String address) {
    final given = _address(address);
    if (given == null) {
      _say('That isn\'t an address: give it as <host>:<port>.');
      return;
    }
    if (_calls.length + _options.calls.length >= 16) {
      _say('It calls 16 addresses already.');
      return;
    }
    _calls.add(given);
    if (_peer case final peer?) {
      if (_callAt(peer, given.$1, given.$2)) {
        _say('Calling ${given.$1}:${given.$2} too.');
      }
    } else {
      _say('It calls ${given.$1}:${given.$2} once "online".');
    }
  }

  bool _callAt(SyncPeer peer, String host, int port) {
    try {
      return peer.addKnownAddress(
        host,
        port,
        source: AddressSource.enteredByPerson,
      );
    } on ArgumentError catch (error) {
      _say('Can\'t call $host:$port: ${error.message}');
      return false;
    }
  }

  Future<void> offline() async {
    final peer = _peer;
    if (peer == null) {
      _say('Already offline.');
      return;
    }
    _peer = null;
    await peer.close();
    _say('Offline. The notes stay here; edits wait until "online".');
  }

  Future<void> close() async {
    final peer = _peer;
    _peer = null;
    await peer?.close();
  }

  /// The name of the device with [key], as this device knows it.
  String _nameOf(ConnectionKey key) =>
      _known.values.where((d) => d.connection == key).firstOrNull?.name ??
      'a device not known here';

  /// The name of the device that writes as [writer].
  String _writerName(PeerId writer) => writer == _state.writer
      ? _state.name
      : _known[writer]?.name ?? 'a writer not known here';

  void _connected(Connection connection) {
    final name = _nameOf(connection.remote);
    final RecordSession session;
    try {
      session = RecordSession.over(
        connection,
        engramLimits: _limits,
        checker: _checker,
        store: this,
        budget: _budget,
        onAppError: _appFailed,
        onOtherVersion: (seen) => _say(
          '! ${_labelOf(seen.document)}: $name offered another version of an '
          'edit held here.',
        ),
        notes: this,
        files: this,
      );
    } on ArgumentError catch (error) {
      _say('Not syncing with $name: ${error.message}');
      return;
    }
    _sessions[session] = (connection: connection, name: name);
    _say(
      'Connected to $name, at ${connection.address.address}. Catching up...',
    );
    // The devices notes first, this device's own before the rest, so that a
    // device that doesn't know every writer yet learns them before catching
    // up brings it their records. Usually they win that race; if not, see
    // _learnDevices.
    final own = _idOf('$_devicesOf${_state.writer}');
    for (final note in [
      ?_notes[own],
      for (final note in _notes.values)
        if (note.id != own && _devicesNotes.containsKey(note.id)) note,
    ]) {
      _send(session, note, [
        for (final MapEntry(key: edit, value: held) in note.merged)
          (edit: edit, hash: held.hash, length: held.bytes.length),
      ], passingOn: true);
    }
    unawaited(
      session.done.then((end) {
        final open = _sessions.remove(session);
        _say('Disconnected from ${open?.name ?? name} (${end.name}).');
      }),
    );
    unawaited(_catchingUp(session, name));
  }

  Future<void> _catchingUp(RecordSession session, String name) async {
    final result = await session.caughtUp;
    if (result == null || session.isEnded) return;
    if (result.complete) _inStep = true;
    _say(
      'In step with $name${result.complete ? '' : ', as far as it could get'}: '
      '${result.bucketsDiffering} of $bucketCount buckets differed, '
      '${_count(result.notesAsked, 'note')} asked about, '
      '${result.notesWalked} walked back.',
    );
    _lookForFiles();
  }

  // --- The devices ---

  /// Prints an invite for a new device to paste.
  void invite() {
    if (_known.length + 1 >= _mostDevices) {
      _say('The engram has $_mostDevices devices already: no more fit.');
      return;
    }
    _say(
      'Paste this invite into the new device. It carries the engram key, so '
      'use it only for made-up notes:',
    );
    _sayPlain(
      _encodeCode({
        'kind': 'invite',
        'engram': _hex(_engram.bytes),
        'keyId': _hex(_key.id.bytes),
        'secret': _hex(_key.secret),
        'noteLimit': _limits.noteLimit,
        'fileCap': _limits.fileCap,
        ..._fieldsOf(_me),
      }),
    );
    _say('Then type "peer " here and paste the reply it prints.');
  }

  _Other get _me => (
    connection: _connection.publicKey,
    signing: _signing.publicKey,
    writer: _state.writer,
    name: _state.name,
  );

  /// Lets in the device whose reply is [code], and lists it in the devices
  /// note, so the others learn it too.
  Future<void> admit(String code) async {
    final _Other other;
    try {
      final reply = _decodeCode(code);
      if (reply['kind'] != 'reply' ||
          !_same(_hexField(reply, 'engram', 16), _engram.bytes)) {
        throw const FormatException(
          'That isn\'t a reply to this engram\'s '
          'invite.',
        );
      }
      other = _otherFrom(reply);
    } on FormatException catch (error) {
      _say(error.message);
      return;
    }
    if (other.writer == _state.writer ||
        other.connection == _connection.publicKey) {
      _say('That is this device\'s own reply.');
      return;
    }
    if (_known.containsKey(other.writer) ||
        _known.values.any((d) => d.connection == other.connection)) {
      _say('${other.name} is in the engram already.');
      return;
    }
    if (other.name == _state.name ||
        _known.values.any((d) => d.name == other.name)) {
      _say(
        'A device called ${other.name} is in the engram already: start the '
        'new one with another --name.',
      );
      return;
    }
    if (_known.length + 1 >= _mostDevices) {
      _say('The engram has $_mostDevices devices already: no more fit.');
      return;
    }
    if (!_inStep) {
      _say('Catching up first: try again once in step.');
      return;
    }
    // Every device the note doesn't list yet, this one and the new one too.
    final listed = _listedDevices();
    final ownNote = '$_devicesOf${_state.writer}';
    final missing = [
      for (final device in [_me, ..._known.values, other])
        if (!listed.contains(device.writer)) _lineOf(device),
    ];
    final now = _notes[_idOf(ownNote)]?.text.value ?? '';
    final size =
        utf8.encode(now).length +
        utf8.encode('${now.isEmpty ? '' : '\n'}${missing.join('\n')}').length;
    final fits = size <= _limits.noteLimit;
    if (!fits && _known.isNotEmpty) {
      _say(
        'Its devices note can\'t list ${other.name} under this engram\'s '
        'note limit of ${_limits.noteLimit} bytes, so it can\'t join.',
      );
      return;
    }
    _learn(other);
    await _saveState();
    _say('${other.name} is in. It connects once Enter is pressed on it.');
    if (fits) {
      await _edit(ownNote, (note) {
        final lines = missing.join('\n');
        return (
          note.text.value.isEmpty ? lines : '\n$lines',
          'lists ${_count(missing.length, 'device')}',
        );
      });
    } else {
      _say(
        'The note limit is too small to list devices: these two know each '
        'other from their codes, but no third can join.',
      );
    }
    _peer?.wantsToSend(_engram);
  }

  /// The writers this device's devices note lists.
  Set<PeerId> _listedDevices() => {
    for (final line in LineSplitter.split(
      _notes[_idOf('$_devicesOf${_state.writer}')]?.text.value ?? '',
    ))
      if (_deviceFrom(line) case final device?) device.writer,
  };

  _Other? _deviceFrom(String line) {
    final match = _deviceLine.firstMatch(line);
    if (match == null) return null;
    try {
      return (
        connection: ConnectionKey(_hexField({'h': match[1]}, 'h', 32)),
        signing: SigningKey(_hexField({'h': match[2]}, 'h', 32)),
        writer: PeerId.parse(match[3]!),
        name: match[4]!,
      );
    } catch (_) {
      return null;
    }
  }

  void _learn(_Other other) {
    _known[other.writer] = other;
    final id = _idOf('$_devicesOf${other.writer}');
    _devicesNotes[id] = other.writer;
    if (_notes[id] case final held? when !_onlyBy(held, other.writer)) {
      _keepOnlyOwner(held, other.writer);
    }
    _pairing.devices.add(other);
  }

  Future<void> _saveState() async {
    if (_options.state case final path?) await _state.save(path);
  }

  /// Learns each device [note] lists that this one doesn't know, and
  /// catches up again if it turned away records any of them wrote.
  Future<void> _learnDevices(_Note note) async {
    final owner = _devicesNotes[note.id];
    if (owner == null || !_onlyBy(note, owner)) return;
    final learned = <String>[];
    final learnedWriters = <PeerId>[];
    var again = false;
    for (final line in LineSplitter.split(note.text.value)) {
      final device = _deviceFrom(line);
      if (device == null ||
          device.writer == _state.writer ||
          _known.containsKey(device.writer) ||
          _known.values.any((d) => d.connection == device.connection) ||
          device.connection == _connection.publicKey) {
        continue;
      }
      if (_known.length + 1 >= _mostDevices) {
        _say('${device.name} left out: $_mostDevices devices are known here.');
        continue;
      }
      // By the name it gave itself, if its own devices note says.
      final named = _nameFromOwnNote(device.writer);
      final learnt = named == null ? device : _renamed(device, named);
      _learn(learnt);
      learned.add(learnt.name);
      learnedWriters.add(learnt.writer);
      again = _missed.remove(device.writer) || again;
    }
    // A device's own note names it: its last line for itself.
    var renamed = false;
    final known = _known[owner];
    if (known != null) {
      final named = _nameFromOwnNote(owner);
      if (named != null && named != known.name) {
        _replace(_renamed(known, named));
        renamed = true;
        _say('${known.name} is now called $named.');
      }
    }
    if (learned.isEmpty) {
      if (renamed) await _saveState();
      return;
    }
    await _saveState();
    _say(
      'Knows ${learned.join(', ')} now, from ${_writerName(owner)}\'s '
      'devices note.',
    );
    // Their own devices notes, if held already, tell more.
    for (final writer in learnedWriters) {
      if (_notes[_idOf('$_devicesOf$writer')] case final theirs?) {
        await _learnDevices(theirs);
      }
    }
    if (again) _catchUpAgain();
    _peer?.wantsToSend(_engram);
  }

  /// Builds [note] again from [owner]'s edits alone, dropping the rest: a
  /// member wrote into it before this device knew whose it was. An owner
  /// never merges another's edit into its own devices note, so its edits
  /// never build on one.
  void _keepOnlyOwner(_Note note, PeerId owner) {
    final clean = _Note(note.id, _state.writer);
    final theirs = [
      for (final change in note.doc.exportChanges())
        if (change.id.peerId == owner) change,
    ]..sort((a, b) => a.id.hlc.compareTo(b.id.hlc));
    var dropped = 0;
    for (final MapEntry(key: edit, value: held) in note.records.entries) {
      if (edit.peerId == owner) {
        clean.records[edit] = held;
      } else {
        dropped++;
        _heldBytes -= held.bytes.length;
      }
    }
    for (final change in note.waiting) {
      if (change.id.peerId == owner) clean.waiting.add(change);
    }
    for (final held in clean.records.values) {
      held.merged = false;
    }
    clean.waiting.insertAll(0, theirs);
    clean.mergeWaiting();
    _waiting += clean.waiting.length - note.waiting.length;
    _notes[note.id] = clean;
    _say(
      '${_writerName(owner)}\'s devices note held '
      '${_count(dropped, 'edit')} by others: dropped.',
    );
  }

  /// Builds [note] again without the edits in [drop], which made it
  /// unreadable, and without their records.
  void _rebuildWithout(_Note note, Set<OperationId> drop) {
    final clean = _Note(note.id, _state.writer);
    final kept = [
      for (final change in note.doc.exportChanges())
        if (!drop.contains(change.id)) change,
    ]..sort((a, b) => a.id.hlc.compareTo(b.id.hlc));
    for (final MapEntry(key: edit, value: held) in note.records.entries) {
      if (drop.contains(edit)) {
        _heldBytes -= held.bytes.length;
      } else {
        clean.records[edit] = held..merged = false;
      }
    }
    clean.waiting.addAll(note.waiting);
    clean.waiting.insertAll(0, kept);
    clean.mergeWaiting();
    _waiting += clean.waiting.length - note.waiting.length;
    _notes[note.id] = clean;
  }

  /// Whether every record [note] holds was written by [writer].
  bool _onlyBy(_Note note, PeerId writer) =>
      note.records.keys.every((edit) => edit.peerId == writer);

  DateTime? _caughtUpAgain;
  Timer? _catchUpLater;

  /// Closes every connection and calls again, so each catches up afresh and
  /// brings the records turned away before their writers were known. At
  /// most once a minute, as a member could otherwise make it happen at will.
  void _catchUpAgain() {
    if (_sessions.isEmpty || _catchUpLater != null) return;
    final last = _caughtUpAgain;
    final wait = last == null
        ? Duration.zero
        : const Duration(minutes: 1) - DateTime.now().difference(last);
    if (wait > Duration.zero) {
      _catchUpLater = Timer(wait, () {
        _catchUpLater = null;
        _catchUpAgain();
      });
      return;
    }
    _caughtUpAgain = DateTime.now();
    _say(
      'Records were turned away before their writers were known here: '
      'catching up again with '
      '${_sessions.values.map((s) => s.name).join(', ')}, which calls again '
      'in about 30 seconds.',
    );
    // Once the record being saved is acknowledged; calling again then starts
    // a new catch-up with each.
    Timer.run(() {
      for (final session in [..._sessions.values]) {
        session.connection.close();
      }
      _peer?.wantsToSend(_engram);
    });
  }

  /// Renames this device to [name], here and, through its devices note, on
  /// every other.
  Future<void> rename(String name) async {
    if (!_nameShape.hasMatch(name)) {
      _say('A name is 1 to 16 letters, digits, - or _.');
      return;
    }
    if (name == _state.name) {
      _say('This device is called $name already.');
      return;
    }
    if (_known.values.any((d) => d.name == name)) {
      _say('Another device is called $name.');
      return;
    }
    if (!_inStep) {
      _say('Catching up first: try again once in step.');
      return;
    }
    final ownNote = '$_devicesOf${_state.writer}';
    final now = _notes[_idOf(ownNote)]?.text.value ?? '';
    final line = _lineOf(_renamed(_me, name));
    final size =
        utf8.encode(now).length +
        utf8.encode('${now.isEmpty ? '' : '\n'}$line').length;
    if (size > _limits.noteLimit) {
      _say(
        'Its devices note can\'t hold another line under this engram\'s '
        'note limit of ${_limits.noteLimit} bytes, so the others wouldn\'t '
        'learn the name.',
      );
      return;
    }
    final was = _state.name;
    _state.name = name;
    await _saveState();
    _say('This device is called $name now, not $was. Telling the others...');
    await _edit(ownNote, (note) {
      return (note.text.value.isEmpty ? line : '\n$line', 'renames it');
    });
  }

  /// The name [writer] last gave itself in its own devices note, if this
  /// device holds that note and it says.
  String? _nameFromOwnNote(PeerId writer) {
    final note = _notes[_idOf('$_devicesOf$writer')];
    if (note == null || !_onlyBy(note, writer)) return null;
    String? name;
    for (final line in LineSplitter.split(note.text.value)) {
      if (_deviceFrom(line) case final device? when device.writer == writer) {
        name = device.name;
      }
    }
    return name;
  }

  _Other _renamed(_Other device, String name) => (
    connection: device.connection,
    signing: device.signing,
    writer: device.writer,
    name: name,
  );

  /// Puts [device] in place of the one known with its writer, under its new
  /// name, in the state and the sessions too.
  void _replace(_Other device) {
    _known[device.writer] = device;
    final devices = _pairing.devices;
    final at = devices.indexWhere((d) => d.writer == device.writer);
    if (at >= 0) devices[at] = device;
    for (final session in [..._sessions.keys]) {
      final open = _sessions[session]!;
      if (open.connection.remote == device.connection) {
        _sessions[session] = (connection: open.connection, name: device.name);
      }
    }
  }

  void listDevices() {
    _say('  ${_state.name}: this device');
    final connected = {for (final s in _sessions.values) s.connection.remote};
    for (final device in _known.values) {
      _say(
        '  ${device.name}'
        '${connected.contains(device.connection) ? ': connected' : ''}',
      );
    }
  }

  void _appFailed(Object error, StackTrace stack) =>
      _say('! The app failed: $error');

  // --- Writing ---

  Future<void> write(String name, String line) => _edit(name, (note) {
    final now = note.text.value;
    return (
      now.isEmpty ? line : '\n$line',
      'adds ${utf8.encode(line).length} bytes',
    );
  });

  Future<void> fill(String name) => _edit(name, (note) {
    final left = _limits.noteLimit - utf8.encode(note.text.value).length;
    return ('x' * left, 'fills it with $left bytes');
  });

  /// Adds to the note called [name] the text [what] gives, if it stays
  /// within the note limit, then seals each new change and offers it.
  Future<void> _edit(
    String name,
    (String, String) Function(_Note note) what,
  ) async {
    if (!_inStep) {
      _say('Catching up first: try again once in step.');
      return;
    }
    if (name.length > 64) {
      _say('A name is at most 64 characters.');
      return;
    }
    final note = _notes[_idOf(name)] ??= _Note(_idOf(name), _state.writer);
    final (added, said) = what(note);
    if (added.isEmpty) {
      _say('$name is full already.');
      return;
    }
    final size =
        utf8.encode(note.text.value).length + utf8.encode(added).length;
    if (size > _limits.noteLimit) {
      _say(
        'Refused before sealing: $name would be $size bytes, over the '
        'engram\'s note limit of ${_limits.noteLimit}.',
      );
      return;
    }
    if (note.meta.value['name'] == null) note.meta.set('name', name);
    note.text.insert(note.text.value.length, added);

    final fresh = [
      for (final change in note.doc.exportChanges())
        if (!note.records.containsKey(change.id)) change,
    ]..sort((a, b) => a.id.hlc.compareTo(b.id.hlc));
    final entries = <OfferEntry>[];
    for (final change in fresh) {
      final SealedRecord sealed;
      try {
        sealed = await sealEditRecord(
          engram: _engram,
          document: note.id,
          change: change,
          dependencies: {
            for (final edit in change.deps) edit: note.records[edit]!.hash,
          },
          key: _key,
          signer: _signing,
          limits: _limits,
        );
      } on ArgumentError catch (error) {
        _say('Refused before sending: ${error.message}.');
        return;
      }
      note.records[change.id] = _Held(sealed.hash, sealed.bytes, [
        for (final edit in change.deps)
          (edit: edit, hash: note.records[edit]!.hash),
      ], merged: true);
      entries.add((
        edit: change.id,
        hash: sealed.hash,
        length: sealed.bytes.length,
      ));
    }
    _say(
      '$name: $said, in ${_count(entries.length, 'record')} of '
      '${_sizes(entries.map((e) => e.length))}.',
    );
    _offer(note, entries);
  }

  void _offer(_Note note, List<OfferEntry> entries) {
    if (_sessions.isEmpty) {
      if (_peer case final peer?) {
        peer.wantsToSend(_engram);
        _say('Not connected: it goes once they meet.');
      } else {
        _say('Offline: it goes once "online" meets another device.');
      }
      return;
    }
    for (final session in [..._sessions.keys]) {
      _send(session, note, entries, passingOn: false);
    }
  }

  /// Offers [entries], records received, to every device connected, so those
  /// that never meet their writer get them too. Those held there already,
  /// as by the device they came from, go unsaid.
  void _passOn(_Note note, List<OfferEntry> entries) {
    for (final session in [..._sessions.keys]) {
      _send(session, note, entries, passingOn: true);
    }
  }

  /// Offers waiting to go, for each session. One goes at a time, so a
  /// session never has more than [maxOffersWaiting] waiting.
  final _outbox = <RecordSession, List<_Outgoing>>{};

  /// Queues [entries] for [session], with those of the offer before if it is
  /// for the same note, up to [maxOfferEntries] in each.
  void _send(
    RecordSession session,
    _Note note,
    List<OfferEntry> entries, {
    required bool passingOn,
  }) {
    final box = _outbox[session];
    final start = box == null;
    final queue = _outbox[session] ??= [];
    for (final entry in entries) {
      final last = queue.lastOrNull;
      if (last != null &&
          last.note == note &&
          last.passingOn == passingOn &&
          last.entries.length < maxOfferEntries) {
        last.entries.add(entry);
      } else if (queue.length < 256) {
        queue.add((note: note, entries: [entry], passingOn: passingOn));
      } else if (!passingOn) {
        _say(
          '${note.label}: not sent to ${_sessions[session]?.name}, too much '
          'is waiting. It goes when they next meet.',
        );
        break;
      }
      // Passed on past that: it goes at the next catch-up.
    }
    if (start) unawaited(_drain(session));
  }

  Future<void> _drain(RecordSession session) async {
    final queue = _outbox[session]!;
    while (queue.isNotEmpty) {
      final next = queue.removeAt(0);
      await _offerTo(
        session,
        next.note,
        next.entries,
        passingOn: next.passingOn,
      );
    }
    _outbox.remove(session);
  }

  Future<void> _offerTo(
    RecordSession session,
    _Note note,
    List<OfferEntry> entries, {
    bool passingOn = false,
  }) async {
    final name = _sessions[session]?.name ?? 'a device';
    final List<RecordAnswer> answers;
    try {
      answers = await session.offer(note.id, entries);
    } on SessionEnded {
      if (!passingOn) {
        _say(
          '${note.label}: not sent to $name, the connection closed. It goes '
          'when they next meet.',
        );
      }
      return;
    } on StateError catch (error) {
      if (!passingOn) {
        _say(
          '${note.label}: not sent to $name: ${error.message} It goes when '
          'they next meet.',
        );
      }
      return;
    }
    for (final (i, answer) in answers.indexed) {
      if (passingOn && answer is NotWanted) continue;
      _say(
        '→ $name, ${note.label}: ${_answer(answer)}, '
        '${_size(entries[i].length)}'
        '${passingOn ? ', passed on' : ''}',
      );
    }
  }

  // --- Reading ---

  void show(String name) {
    final note = _notes[_idOf(name)];
    if (note == null) {
      _say('No note called $name here.');
      return;
    }
    final text = note.text.value;
    final bytes = utf8.encode(text).length;
    final lines = text.isEmpty ? 0 : '\n'.allMatches(text).length + 1;
    _say(
      '$name: $bytes bytes in $lines line${lines == 1 ? '' : 's'}, '
      '${note.records.length} records'
      '${note.waiting.isEmpty ? '' : ', ${note.waiting.length} waiting'}',
    );
    // Each line whole, unless it is long.
    for (final line in LineSplitter.split(text)) {
      _sayPlain(
        line.length > 200
            ? '${line.substring(0, 200)}... (${line.length - 200} more)'
            : line,
      );
    }
  }

  void list() {
    if (_notes.isEmpty) {
      _say('No notes here yet.');
      return;
    }
    for (final note in _notes.values) {
      _say(
        '  ${note.label}: ${utf8.encode(note.text.value).length} bytes, '
        '${note.records.length} records',
      );
    }
  }

  String _labelOf(DocumentId id) => _notes[id]?.label ?? id.toUlid();

  // --- RecordPolicy ---

  @override
  Future<Signer?> signerOf(EnsembleId engram, PeerId writer) async {
    if (engram != _engram) return null;
    if (writer == _state.writer) {
      return (key: _signing.publicKey, standing: WriterStanding.writer);
    }
    final other = _known[writer];
    if (other == null) {
      // Turned away for now: kept, a few, to catch up again once known.
      if (_missed.length < _mostDevices) _missed.add(writer);
      return null;
    }
    return (key: other.signing, standing: WriterStanding.writer);
  }

  @override
  Future<EngramKey?> engramKey(EnsembleId engram, KeyId id) async =>
      engram == _engram && id == _key.id ? _key : null;

  @override
  Future<List<RecordHash?>> held(
    EnsembleId engram,
    DocumentId document,
    List<OperationId> edits,
  ) async => [for (final edit in edits) _notes[document]?.records[edit]?.hash];

  // --- RecordStore ---

  @override
  Stream<List<int>> openRecord(
    EnsembleId engram,
    DocumentId document,
    OperationId edit,
  ) {
    final held = _notes[document]?.records[edit];
    return held == null
        ? Stream.error(StateError('No record of $edit here.'))
        : Stream.value(held.bytes);
  }

  /// Records kept but never merged: the last 64.
  final _aside = <({RecordCheck check, Uint8List record})>[];

  /// Drops the change that has waited longest, in any note, and its record.
  void _dropOldestWaiting() {
    _Note? oldest;
    for (final note in _notes.values) {
      if (note.waiting.isEmpty) continue;
      if (oldest == null ||
          note.waiting.first.id.hlc.compareTo(oldest.waiting.first.id.hlc) <
              0) {
        oldest = note;
      }
    }
    if (oldest == null) return;
    final change = oldest.waiting.removeAt(0);
    if (oldest.records.remove(change.id) case final held?) {
      _heldBytes -= held.bytes.length;
    }
    _waiting--;
  }

  /// Bytes of records received and held, and changes held waiting on others.
  var _heldBytes = 0;
  var _waiting = 0;

  @override
  Future<void> save(
    EnsembleId engram,
    RecordCheck check,
    Uint8List record,
  ) async {
    final header = check.header!;
    final verdict = '${check.verdict.name} (${check.reason.name})';
    if (check.verdict != Verdict.accepted && check.verdict != Verdict.pending) {
      // Quarantined or conflicting: kept aside, as the other device is told,
      // but never merged. A real app checks a quarantined one again once it
      // has the key or schema, and shows a conflicting one to the person.
      _aside.add((check: check, record: record));
      if (_aside.length > 64) _aside.removeAt(0);
      _say(
        '← ${_labelOf(header.document)}, by '
        '${_writerName(header.edit.peerId)}: $verdict, kept aside, not '
        'merged.',
      );
      return;
    }
    final owner = _devicesNotes[header.document];
    if (owner != null && header.edit.peerId != owner) {
      // Only a device writes its devices note: another member's edit in it
      // could rename it, or let in keys of its own choosing.
      _aside.add((check: check, record: record));
      if (_aside.length > 64) _aside.removeAt(0);
      _say(
        '← ${_writerName(owner)}\'s devices note, by '
        '${_writerName(header.edit.peerId)}: $verdict, kept aside, not '
        'merged: only ${_writerName(owner)} writes it.',
      );
      return;
    }
    if (_notes[header.document]?.records.containsKey(header.edit) ?? false) {
      return;
    }
    // Everything is held in memory, so only so much.
    if (_heldBytes + record.length > _mostHeldBytes) {
      throw StateError(
        'This device holds $_mostHeldBytes bytes of records already, the '
        'most it holds.',
      );
    }
    if (!_notes.containsKey(header.document) && _notes.length >= _mostNotes) {
      throw StateError('This device holds $_mostNotes notes already.');
    }
    // Past the most held waiting, the oldest gives way, rather than refuse
    // the very record they wait on. Catching up brings it again.
    if (_waiting >= _mostWaiting) _dropOldestWaiting();
    final note = _notes[header.document] ??= _Note(
      header.document,
      _state.writer,
    );
    _heldBytes += record.length;
    note.records[header.edit] = _Held(
      check.hash!,
      record,
      header.dependencies,
      merged: false,
    );
    note.waiting.add(check.change!);
    _waiting++;
    final merged = note.mergeWaiting();
    _waiting -= merged.length;
    if (merged.isNotEmpty && !note.readable) {
      _rebuildWithout(note, merged.toSet());
      _say(
        '← ${_labelOf(header.document)}, by '
        '${_writerName(header.edit.peerId)}: $verdict, but it left the note '
        'unreadable, so it and ${_count(merged.length - 1, 'edit')} merged '
        'with it are dropped.',
      );
      return;
    }
    _say(
      '← ${note.label}, by ${_writerName(header.edit.peerId)}: $verdict, '
      '${_size(record.length)}'
      '${merged.length > 1 ? ', and ${merged.length - 1} waiting merged with '
                'it' : ''}'
      '${note.waiting.isEmpty ? '' : ', ${note.waiting.length} waiting'}.',
    );
    if (merged.isEmpty) return;
    _passOn(note, [
      for (final edit in merged)
        (
          edit: edit,
          hash: note.records[edit]!.hash,
          length: note.records[edit]!.bytes.length,
        ),
    ]);
    if (_devicesNotes.containsKey(note.id)) await _learnDevices(note);
    if (note.id == _filesNote) _lookForFiles();
  }

  // --- NoteIndex, over merged records only ---

  List<({OperationId edit, RecordHash hash})> _headsIn(_Note note) {
    final builtOn = {
      for (final held in note.merged)
        for (final dependency in held.value.dependencies) dependency.edit,
    };
    return [
      for (final MapEntry(key: edit, value: held) in note.merged)
        if (!builtOn.contains(edit)) (edit: edit, hash: held.hash),
    ];
  }

  @override
  Stream<NoteSummary> summaries(
    EnsembleId engram, {
    int? bucket,
    DocumentId? after,
  }) async* {
    if (engram != _engram) return;
    final ids = _notes.keys.toList()..sort();
    for (final id in ids) {
      if (bucket != null && bucketOf(id) != bucket) continue;
      if (after != null && id.compareTo(after) <= 0) continue;
      final heads = _headsIn(_notes[id]!);
      if (heads.isEmpty) continue;
      yield NoteSummary(id, NoteSummary.of(heads));
    }
  }

  @override
  Future<List<VersionEntry>> versionOf(
    EnsembleId engram,
    DocumentId document,
  ) async {
    final latest = <PeerId, HybridLogicalClock>{};
    for (final edit
        in _notes[document]?.merged.map((e) => e.key) ??
            const <OperationId>[]) {
      final clock = latest[edit.peerId];
      if (clock == null || edit.hlc.compareTo(clock) > 0) {
        latest[edit.peerId] = edit.hlc;
      }
    }
    return [
      for (final MapEntry(key: writer, value: clock) in latest.entries)
        (writer: writer, clock: clock),
    ];
  }

  @override
  Stream<OfferEntry> editsAfter(
    EnsembleId engram,
    DocumentId document,
    List<VersionEntry> vector,
  ) async* {
    final seen = {for (final v in vector) v.writer: v.clock};
    final note = _notes[document];
    if (note == null) return;
    // In clock order, so each comes after what it builds on.
    final newer = [
      for (final MapEntry(key: edit, value: held) in note.merged)
        if (seen[edit.peerId] == null ||
            edit.hlc.compareTo(seen[edit.peerId]!) > 0)
          (edit: edit, hash: held.hash, length: held.bytes.length),
    ]..sort((a, b) => a.edit.hlc.compareTo(b.edit.hlc));
    yield* Stream.fromIterable(newer);
  }

  @override
  Stream<({OperationId edit, RecordHash hash})> headsOf(
    EnsembleId engram,
    DocumentId document,
  ) {
    final note = _notes[document];
    return Stream.fromIterable(note == null ? const [] : _headsIn(note));
  }

  _Held? _mergedHeld(DocumentId document, OperationId edit) {
    final held = _notes[document]?.records[edit];
    return held != null && held.merged ? held : null;
  }

  @override
  Future<List<List<Dependency>?>> dependenciesOf(
    EnsembleId engram,
    DocumentId document,
    List<OperationId> edits,
  ) async => [
    for (final edit in edits) _mergedHeld(document, edit)?.dependencies,
  ];

  @override
  Future<List<OfferEntry?>> entriesOf(
    EnsembleId engram,
    DocumentId document,
    List<OperationId> edits,
  ) async => [
    for (final edit in edits)
      if (_mergedHeld(document, edit) case final held?)
        (edit: edit, hash: held.hash, length: held.bytes.length)
      else
        null,
  ];

  // --- Files this device shares ---

  /// Each file this device serves, by its name on the wire.
  final _shared = <FileName, ({String path, int size})>{};

  @override
  Future<int?> fileSize(EnsembleId engram, KeyId key, FileName name) async =>
      engram == _engram && key == _key.id ? _shared[name]?.size : null;

  @override
  Stream<List<int>> openFile(
    EnsembleId engram,
    KeyId key,
    FileName name,
    int offset,
  ) => File(_shared[name]!.path).openRead(offset);

  Future<void> _serve(Uint8List sha256, String path, int size) async =>
      _shared[await fileName(_key, sha256)] = (
        path: File(path).absolute.path,
        size: size,
      );

  Future<void> share(String path) async {
    if (!_inStep) {
      _say('Catching up first: try again once in step.');
      return;
    }
    final file = File(path);
    if (!await file.exists()) {
      _say('No file at $path.');
      return;
    }
    final size = await file.length();
    if (size > _limits.fileCap) {
      _say(
        'Refused before its first byte: $path is $size bytes, over the '
        'engram\'s file cap of ${_limits.fileCap}.',
      );
      return;
    }
    final sha256 = await _hashOf(file.openRead());
    await _serve(sha256, file.path, size);
    final name = _safeName(file.uri.pathSegments.last, _hex(sha256));
    _say('Sharing $name, $size bytes: listing it in the files note.');
    await _list('file', sha256, size, name);
  }

  /// Shares the directory at [path] as it stands now: a manifest of its
  /// folders and files, listed in the files note, then each file by its
  /// hash.
  Future<void> shareDirectory(String path) async {
    if (!_inStep) {
      _say('Catching up first: try again once in step.');
      return;
    }
    final directory = Directory(withoutTrailingSlashes(path));
    if (!await directory.exists()) {
      _say('No directory at $path.');
      return;
    }
    _say('Reading $path...');
    final Walked walked;
    try {
      walked = await walkTree(directory, fileCap: _limits.fileCap);
    } on FormatException catch (error) {
      _say('Refused before its first byte: ${error.message}');
      return;
    } on FileSystemException catch (error) {
      _say('Can\'t read $path: ${error.message}');
      return;
    }
    final manifest = encodeManifest(walked.entries);
    try {
      // Whatever the others would refuse, refused here first.
      decodeManifest(manifest, fileCap: _limits.fileCap);
    } on FormatException catch (error) {
      _say('Refused before its first byte: ${error.message}');
      return;
    }
    if (manifest.length > mostManifestBytes ||
        manifest.length > _limits.fileCap) {
      _say(
        'Refused before its first byte: its manifest is ${manifest.length} '
        'bytes, over the engram\'s file cap or the most a manifest may be.',
      );
      return;
    }
    for (final entry in walked.entries) {
      if (entry.isFolder) continue;
      await _serve(
        entry.sha256!,
        '${directory.path}/${entry.path}',
        entry.size,
      );
    }
    final sha256 = await _hashOf(Stream.value(manifest));
    final out = Directory(_options.out);
    await out.create(recursive: true);
    final kept = File('${out.path}/.${_hex(sha256)}.manifest');
    await kept.writeAsBytes(manifest);
    await _serve(sha256, kept.path, manifest.length);

    final segments = directory.absolute.uri.pathSegments.where(
      (s) => s.isNotEmpty,
    );
    final name = _safeName(segments.lastOrNull ?? '', _hex(sha256));
    final files = walked.entries.where((e) => !e.isFolder);
    if (walked.skipped.isNotEmpty) {
      _say(
        'Skipped ${_count(walked.skipped.length, 'link')} or other things '
        'neither folder nor file: ${walked.skipped.take(3).join(', ')}'
        '${walked.skipped.length > 3 ? '...' : ''}',
      );
    }
    _say(
      'Sharing directory $name: ${_count(files.length, 'file')} in '
      '${_count(walked.entries.length - files.length, 'folder')}, '
      '${files.fold(0, (sum, e) => sum + e.size)} bytes, in a manifest of '
      '${manifest.length} bytes: listing it in the files note.',
    );
    await _list('directory', sha256, manifest.length, name);
  }

  /// Adds a line for a [kind] shared to the files note.
  Future<void> _list(String kind, Uint8List sha256, int size, String name) =>
      _edit('files', (note) {
        final line = '$kind ${_hex(sha256)} $size ${_state.writer} $name';
        return (note.text.value.isEmpty ? line : '\n$line', 'lists $name');
      });

  // --- Files this device fetches ---

  final _queue = <_FileRef>[];
  final _queued = <String>{};
  final _done = <String>{};
  var _fetching = false;

  /// The directories being unpacked, by their manifest's SHA-256.
  final _trees = <String, _Tree>{};

  /// Queues each file and directory the files note lists that another
  /// device shared and this one doesn't hold yet, and each file still to
  /// fetch of the directories being unpacked.
  void _lookForFiles() {
    final note = _notes[_filesNote];
    if (note == null) return;
    for (final line in LineSplitter.split(note.text.value)) {
      final match = _fileLine.firstMatch(line);
      if (match == null) continue;
      final directory = match[1] == 'directory';
      final hex = match[2]!;
      final PeerId sharer;
      try {
        sharer = PeerId.parse(match[4]!);
      } catch (_) {
        continue;
      }
      if (sharer == _state.writer ||
          _done.contains(hex) ||
          _queued.contains(hex) ||
          _trees.containsKey(hex)) {
        continue;
      }
      final size = int.parse(match[3]!);
      final name = _safeName(match[5]!, hex);
      if (size > _limits.fileCap || (directory && size > mostManifestBytes)) {
        _say(
          'Refused before its first byte: ${directory ? 'directory ' : ''}'
          '$name is $size bytes, over the engram\'s file cap of '
          '${_limits.fileCap}${directory ? ' or the most a manifest may be' : ''}.',
        );
        _doneWith(hex);
        continue;
      }
      // Past the most queued, the rest wait for the note to be read again.
      if (!directory && _queue.length >= _mostRemembered) continue;
      // Those past the most unpacked at once wait for one to finish.
      if (directory &&
          _trees.length +
                  _queue.where((f) => f.kind == _Kind.manifest).length >=
              _mostTrees) {
        continue;
      }
      _queued.add(hex);
      _queue.add((
        sha256: _hexField({'h': hex}, 'h', 32),
        hex: hex,
        size: size,
        sharer: sharer,
        name: name,
        kind: directory ? _Kind.manifest : _Kind.file,
        tree: null,
      ));
    }
    for (final tree in [..._trees.values]) {
      _queueTree(tree);
    }
    unawaited(_fetchNext());
  }

  /// Queues each file of [tree] still to fetch and not queued.
  void _queueTree(_Tree tree) {
    for (final hex in tree.pending) {
      final first = tree.places[hex]!.first;
      final file = (
        sha256: first.sha256!,
        hex: hex,
        size: first.size,
        sharer: tree.sharer,
        name: first.path,
        kind: _Kind.member,
        tree: tree,
      );
      if (_queued.add(_keyOf(file))) _queue.add(file);
    }
  }

  /// Fetches the files queued, one at a time, from the first device
  /// connected that holds each.
  Future<void> _fetchNext() async {
    if (_fetching || _queue.isEmpty || _sessions.isEmpty) return;
    _fetching = true;
    final file = _queue.removeAt(0);
    try {
      var held = false;
      for (final session in [..._sessions.keys]) {
        if (session.isEnded) continue;
        if (await _fetch(file, session)) {
          held = true;
          break;
        }
      }
      if (!held) _notHeldAnywhere(file);
    } finally {
      _fetching = false;
    }
    unawaited(_fetchNext());
  }

  /// Remembers [hex] as done with, forgetting the oldest past
  /// [_mostRemembered].
  void _doneWith(String hex) {
    _done.remove(hex);
    _done.add(hex);
    if (_done.length > _mostRemembered) _done.remove(_done.first);
  }

  Timer? _retry;

  /// Looks for files again in 5 seconds: one timer however many wait.
  void _retrySoon() {
    _retry ??= Timer(const Duration(seconds: 5), () {
      _retry = null;
      _lookForFiles();
    });
  }

  /// How many times each file held by no device connected was asked for.
  final _asked = <String, int>{};

  /// Asks again every 5 seconds for 5 minutes, as a device passing it on may
  /// not have it yet, then when they next meet.
  void _notHeldAnywhere(_FileRef file) {
    final key = _keyOf(file);
    _queued.remove(key);
    if (file.tree case final tree?) return _treeWaits(tree);
    if (!_asked.containsKey(key) && _asked.length >= _mostRemembered) {
      _asked.remove(_asked.keys.first);
    }
    final times = _asked[key] = (_asked[key] ?? 0) + 1;
    if (times == 1) {
      _say(
        '${_shownAs(file)}: no device connected could send it yet. Asking '
        'again every 5 seconds for a while.',
      );
    }
    if (times < 60) {
      _retrySoon();
    } else {
      _asked.remove(key);
      _say(
        '${_shownAs(file)}: still not held. Asked again when they next meet.',
      );
    }
  }

  /// Holds back the rest of [tree] when no device connected could send its
  /// next file: a device passing the directory on fetches its files in the
  /// same order, so the rest likely aren't held either. One round again in
  /// 5 seconds, for 5 minutes, then when they next meet.
  void _treeWaits(_Tree tree) {
    _queue.removeWhere((f) {
      if (f.tree != tree) return false;
      _queued.remove(_keyOf(f));
      return true;
    });
    if (++tree.waits == 1) {
      _say(
        'directory ${tree.name}: waiting for files no device connected '
        'holds yet. Asking again every 5 seconds for a while.',
      );
    }
    if (tree.waits >= 60) {
      tree.waits = 0;
      _say(
        'directory ${tree.name}: still waiting. Asked again when they next '
        'meet.',
      );
      return;
    }
    tree.retry ??= Timer(const Duration(seconds: 5), () {
      tree.retry = null;
      _lookForFiles();
    });
  }

  /// Fetches [file] from [session]'s device. False if that device doesn't
  /// hold it, or the connection ended midway, so another may be asked.
  Future<bool> _fetch(_FileRef file, RecordSession session) async {
    final from = _sessions[session]?.name ?? 'a device';
    final key = _keyOf(file);
    final label = _shownAs(file);
    final out = Directory(_options.out);
    await out.create(recursive: true);
    final there = File('${out.path}/${file.name}');
    if (file.kind == _Kind.file &&
        await there.exists() &&
        await there.length() == file.size &&
        _same(await _hashOf(there.openRead()), file.sha256)) {
      _say('${file.name} is here already.');
      await _keep(file, there);
      return true;
    }
    // Named by its hash, never by a name the other device chose, and never
    // through a link left there.
    final partPath = '${out.path}/.${file.hex}.part';
    if (await FileSystemEntity.isLink(partPath)) await Link(partPath).delete();
    final arrival = _Arrival(
      File(partPath),
      label,
      file.size,
      from,
      quiet: file.kind == _Kind.member,
    );
    final held = arrival.held;
    final FileResult result;
    try {
      result = await session.fetchFile((
        key: _key.id,
        sha256: file.sha256,
        size: file.size,
      ), arrival);
    } on StateError catch (error) {
      _say('$label waits: ${error.message}');
      _queued.remove(key);
      return true;
    } on SessionEnded {
      _say('$label waits: the connection to $from closed.');
      _queued.remove(key);
      return true;
    } finally {
      await arrival.close();
    }
    if (result.outcome == FileOutcome.notHeld) return false;
    _queued.remove(key);
    _asked.remove(key);
    switch (result.outcome) {
      case FileOutcome.arrived:
        try {
          switch (file.kind) {
            case _Kind.file:
              final kept = await _unused(there);
              await arrival.part.rename(kept.path);
              await _keep(file, kept);
              _say(
                '← ${file.name}, from $from: arrived, SHA-256 checked, '
                '${file.size} bytes${held > 0 ? ', $held of them held from before' : ''}, '
                'in ${kept.path}.',
              );
            case _Kind.manifest:
              await _unpack(file, arrival.part, from);
            case _Kind.member:
              await _place(file, arrival.part);
          }
        } on FileSystemException catch (error) {
          _say('$label: couldn\'t write it: ${error.message}.');
          _giveUp(file);
        }
      case FileOutcome.differs:
        await arrival.part.delete();
        _say(
          '← $label, from $from: arrived, but its SHA-256 isn\'t the one '
          'listed. Not kept.',
        );
        _giveUp(file);
      case FileOutcome.notHeld:
        break;
      case FileOutcome.appFailed:
        _say('$label: couldn\'t write it to ${_options.out}.');
        _giveUp(file);
      case FileOutcome.ended:
        _say(
          '$label: stopped with the connection to $from, at '
          '${result.kept} bytes. It picks up there from whichever device '
          'holds it.',
        );
        return false;
      case FileOutcome.stalled ||
          FileOutcome.badPiece ||
          FileOutcome.senderFailed ||
          FileOutcome.busy:
        _say(
          '$label, from $from: ${result.outcome.name}, at '
          '${result.kept} bytes. Trying again in 5 seconds.',
        );
        _retrySoon();
    }
    return true;
  }

  /// Stops trying for [file]: a directory's file counts as failed.
  void _giveUp(_FileRef file) {
    if (file.tree case final tree?) {
      tree.pending.remove(file.hex);
      final places = tree.places[file.hex]!;
      tree.failed += places.length;
      _progress(tree, const []);
    } else {
      _doneWith(file.hex);
    }
  }

  /// Keeps [file], now at [there], and shares it in turn, so devices that
  /// never meet its sharer can fetch it from here.
  Future<void> _keep(_FileRef file, File there) async {
    _doneWith(file.hex);
    _queued.remove(file.hex);
    await _serve(file.sha256, there.path, file.size);
  }

  /// Builds the directory whose manifest, [file], arrived at [part]: its
  /// folders at once, then each file as it arrives, or from here if this
  /// device holds it already.
  Future<void> _unpack(_FileRef file, File part, String from) async {
    _doneWith(file.hex);
    final out = Directory(_options.out);
    final manifest = await part.rename('${out.path}/.${file.hex}.manifest');
    final List<TreeEntry> entries;
    try {
      entries = decodeManifest(
        await manifest.readAsBytes(),
        fileCap: _limits.fileCap,
      );
    } on FormatException catch (error) {
      await manifest.delete();
      _say('← directory ${file.name}, from $from: refused, ${error.message}');
      return;
    }
    // Shared in turn, like any file, for devices that never meet its sharer.
    await _serve(file.sha256, manifest.path, file.size);

    // The folder it went into before a restart, if any.
    final marker = File('${out.path}/.${file.hex}.directory');
    Directory? root;
    if (await marker.exists()) {
      final before = Directory(await marker.readAsString());
      if (await before.exists() && await _within(out, before)) root = before;
    }
    final again = root != null;
    final tree = _Tree(
      file.hex,
      file.name,
      root ?? await _unusedDirectory(Directory('${out.path}/${file.name}')),
      from,
      file.sharer,
    );
    try {
      await tree.root.create(recursive: true);
      await marker.writeAsString(tree.root.path);
      for (final entry in entries) {
        final path = '${tree.root.path}/${entry.path}';
        if (entry.isFolder) {
          tree.folders++;
          await Directory(path).create(recursive: true);
        } else {
          tree.files++;
          tree.bytes += entry.size;
          await File(path).parent.create(recursive: true);
          tree.places.putIfAbsent(_hex(entry.sha256!), () => []).add(entry);
        }
      }
    } on FileSystemException catch (error) {
      _say(
        '← directory ${file.name}, from $from: couldn\'t build it in '
        '${tree.root.path}: ${error.message}, ${error.path}.',
      );
      return;
    }
    _say(
      '${again ? 'Picking up' : 'Fetching'} directory ${file.name} from '
      '$from: ${_count(tree.files, 'file')} in '
      '${_count(tree.folders, 'folder')}, ${tree.bytes} bytes, into '
      '${tree.root.path}...',
    );
    _trees[tree.hex] = tree;
    for (final MapEntry(key: hex, value: places) in tree.places.entries) {
      if (await _inPlace(tree, places)) {
        final first = '${tree.root.path}/${places.first.path}';
        await _serve(places.first.sha256!, first, places.first.size);
        await _copyInto(tree, places, File(first));
        continue;
      }
      final held = _shared[await fileName(_key, places.first.sha256!)];
      if (held != null && await File(held.path).exists()) {
        await _copyInto(tree, places, File(held.path));
        continue;
      }
      tree.pending.add(hex);
    }
    if (tree.complete) {
      _progress(tree, const []);
      return;
    }
    _queueTree(tree);
  }

  /// Whether each of [places] holds its file already, as after a restart.
  Future<bool> _inPlace(_Tree tree, List<TreeEntry> places) async {
    try {
      for (final place in places) {
        final there = File('${tree.root.path}/${place.path}');
        if (!await there.exists() ||
            await there.length() != place.size ||
            !_same(await _hashOf(there.openRead()), place.sha256!)) {
          return false;
        }
      }
      return true;
    } on FileSystemException {
      return false;
    }
  }

  /// Puts a directory's file, arrived at [part], at each of its places.
  Future<void> _place(_FileRef file, File part) async {
    final tree = file.tree!;
    final places = tree.places[file.hex]!;
    final first = File('${tree.root.path}/${places.first.path}');
    final File moved;
    try {
      if (await first.exists()) await first.delete();
      moved = await part.rename(first.path);
    } on FileSystemException catch (error) {
      _say(
        '${tree.name}/${places.first.path}: couldn\'t write it: '
        '${error.message}.',
      );
      _giveUp(file);
      return;
    }
    await _serve(file.sha256, moved.path, file.size);
    await _copyInto(tree, places, moved);
  }

  /// Puts [source] at each of [places] it isn't at already, executable or
  /// not as it was. A place that can't be written counts as failed.
  Future<void> _copyInto(
    _Tree tree,
    List<TreeEntry> places,
    File source,
  ) async {
    final placed = <TreeEntry>[];
    for (final place in places) {
      final path = '${tree.root.path}/${place.path}';
      try {
        if (File(path).absolute.path != source.absolute.path) {
          await source.copy(path);
        }
        // A copy takes its source's mode, so each is set as it was.
        if (!Platform.isWindows) {
          final executable = (await FileStat.stat(path)).mode & 0x49 != 0;
          if (executable != place.executable) {
            await Process.run('chmod', [place.executable ? '+x' : '-x', path]);
          }
        }
        placed.add(place);
      } on FileSystemException catch (error) {
        _say(
          '${tree.name}/${place.path}: couldn\'t write it: ${error.message}.',
        );
        tree.failed++;
      }
    }
    tree.pending.remove(_hex(places.first.sha256!));
    _progress(tree, placed);
  }

  /// Counts [places] more files of [tree] in, and says how far it is.
  void _progress(_Tree tree, List<TreeEntry> places) {
    // Reported already.
    if (!_trees.containsKey(tree.hex)) return;
    if (places.isNotEmpty) tree.waits = 0;
    tree.filesDone += places.length;
    for (final place in places) {
      tree.bytesDone += place.size;
    }
    if (tree.complete) {
      _trees.remove(tree.hex);
      tree.retry?.cancel();
      _say(
        '← directory ${tree.name}, from ${tree.from}: arrived, '
        '${_count(tree.files - tree.failed, 'file')} in '
        '${_count(tree.folders, 'folder')}, each SHA-256 checked'
        '${tree.failed > 0 ? ', and ${tree.failed} not kept' : ''}, in '
        '${tree.root.path}.',
      );
      // One waiting may start now.
      _lookForFiles();
      return;
    }
    final quarter = tree.files == 0 ? 4 : tree.filesDone * 4 ~/ tree.files;
    if (quarter > tree.shown && quarter < 4) {
      tree.shown = quarter;
      _say(
        '  directory ${tree.name}: ${quarter * 25}%, '
        '${tree.filesDone} of ${tree.files} files, ${tree.bytesDone} of '
        '${tree.bytes} bytes.',
      );
    }
  }
}

/// Where a file being fetched goes: a part file named by its hash, kept
/// across restarts so the fetch can pick up where it stopped.
final class _Arrival implements FileTarget, FileSink {
  _Arrival(this.part, this._name, this._size, this._from, {this.quiet = false});

  final File part;
  final String _name;
  final int _size;
  final String _from;

  /// Whether it prints nothing itself, as for a directory's file.
  final bool quiet;
  RandomAccessFile? _file;
  var _written = 0;
  var _shown = 0;

  @override
  int get held {
    if (!part.existsSync()) return 0;
    final length = part.lengthSync();
    return length > _size ? 0 : length;
  }

  @override
  Stream<List<int>> readHeld(int length) => part.openRead(0, length);

  @override
  Future<FileSink> openAt(int keep) async {
    final file = await part.open(mode: FileMode.append);
    await file.truncate(keep);
    await file.setPosition(keep);
    _file = file;
    _written = keep;
    _shown = keep * 4 ~/ (_size == 0 ? 1 : _size);
    if (quiet) return this;
    _say(
      keep > 0
          ? 'Picking up $_name from $_from at byte $keep of $_size: the '
                'bytes before were checked again.'
          : 'Fetching $_name from $_from, $_size bytes...',
    );
    return this;
  }

  @override
  Future<void> add(Uint8List bytes) async {
    await _file!.writeFrom(bytes);
    _written += bytes.length;
    if (_size == 0 || quiet) return;
    final quarter = _written * 4 ~/ _size;
    if (quarter > _shown && quarter < 4) {
      _shown = quarter;
      _say('  $_name: ${quarter * 25}%, $_written of $_size bytes.');
    }
  }

  @override
  Future<void> close() async {
    final file = _file;
    _file = null;
    await file?.close();
  }
}

/// Lets in the devices this one knows, and nobody else. The manager asks
/// each round, so a device learned is called from the next.
final class _Members implements ConnectionPolicy {
  _Members(this._device);

  final _Device _device;

  @override
  Future<Standing> standingOf(EnsembleId ensemble, ConnectionKey key) async =>
      ensemble == _device._engram &&
          _device._known.values.any((d) => d.connection == key)
      ? Standing.member
      : Standing.stranger;

  @override
  Stream<ConnectionKey> membersOf(EnsembleId ensemble) => Stream.fromIterable([
    if (ensemble == _device._engram)
      for (final device in [..._device._known.values]) device.connection,
  ]);
}

// --- Small helpers ---

String _answer(RecordAnswer answer) => switch (answer) {
  Stored(:final verdict, :final reason) =>
    'stored there, ${verdict.name} (${reason.name})',
  Refused(:final refusal, :final reason) =>
    'refused, ${refusal.name}${reason == null ? '' : ' (${reason.name})'}',
  NotWanted() => 'held there already',
};

String _size(int bytes) => bytes < 10 * 1024
    ? '$bytes bytes'
    : bytes < 10 * 1024 * 1024
    ? '${bytes ~/ 1024} KiB'
    : '${bytes ~/ (1024 * 1024)} MiB';

String _count(int n, String thing) => '$n $thing${n == 1 ? '' : 's'}';

String _sizes(Iterable<int> lengths) => lengths.map(_size).join(' and ');

/// [given], if it is a safe file name, or [fallback].
String _safeName(String given, String fallback) =>
    RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$').hasMatch(given)
    ? given
    : fallback;

/// Whether [inner], links followed, is inside [outer].
Future<bool> _within(Directory outer, Directory inner) async {
  try {
    final from = await outer.resolveSymbolicLinks();
    final to = await inner.resolveSymbolicLinks();
    return to.startsWith('$from${Platform.pathSeparator}');
  } on FileSystemException {
    return false;
  }
}

/// [directory], or the first of name-1, name-2... not taken.
Future<Directory> _unusedDirectory(Directory directory) async {
  if (!await directory.exists() && !await File(directory.path).exists()) {
    return directory;
  }
  for (var i = 1; ; i++) {
    final next = Directory('${directory.path}-$i');
    if (!await next.exists() && !await File(next.path).exists()) return next;
  }
}

/// [file], or the first of name-1, name-2... not taken.
Future<File> _unused(File file) async {
  if (!await file.exists() && !await Directory(file.path).exists()) {
    return file;
  }
  for (var i = 1; ; i++) {
    final next = File('${file.path}-$i');
    if (!await next.exists() && !await Directory(next.path).exists()) {
      return next;
    }
  }
}

Future<Uint8List> _hashOf(Stream<List<int>> bytes) async {
  final sink = Sha256().newHashSink();
  await for (final chunk in bytes) {
    sink.add(chunk);
  }
  sink.close();
  return Uint8List.fromList((await sink.hash()).bytes);
}

final _secure = Random.secure();

Uint8List _random(int length) =>
    Uint8List.fromList([for (var i = 0; i < length; i++) _secure.nextInt(256)]);

String _hex(List<int> bytes) =>
    bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();

bool _same(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
