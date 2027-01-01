// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

// Two devices sync made-up notes and files. Run it on both, each with its
// own folder for the files it receives:
//
//   dart run example/sync.dart --out received-a
//   dart run example/sync.dart --out received-b
//
// Press Enter on the first: it makes a new engram and prints a code. Paste
// that into the second, which prints a reply; paste the reply into the
// first, then press Enter on the second. They find each other on the local
// network, connect, and sync. The code carries the engram's key, which is
// fine only because the notes are made up: it stands in for joining.
//
// Then type, on either:
//
//   note <name> <text>   adds a line to a note, held only in memory
//   fill <name>          fills a note to the note limit: one full-size record
//   file <path>          shares a file; the other device fetches it
//   show <name>          prints a note as this device has it
//   list                 lists the notes this device holds
//   offline, online      leaves the network and comes back, notes kept
//   quit                 stops; so does Ctrl+C
//
// The first device sets the engram's caps, with --note-limit (bytes of a
// note, from 64 to 131072) and --file-cap (bytes of a file); the code carries
// them, since every device of an engram must have the same. A note or file
// over them is refused before anything is sent.
//
// With --state <file>, a device keeps its keys and its pairing there (never
// the notes), and comes back as the same device when run again: it catches
// up its notes from the other, and a file it was fetching picks up where it
// stopped. The file holds the engram key; delete it when done.
//
// Without discovery, as between networks, give the first a fixed port and
// the second its address, as for connect.dart:
//
//   dart run example/sync.dart --out a --port 7400 --no-discovery
//   dart run example/sync.dart --out b --call 192.0.2.7:7400 --no-discovery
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

const _usage =
    'Usage: sync.dart --out <folder> [--state <file>] '
    '[--note-limit <bytes>] [--file-cap <bytes>] [--port <port>] '
    '[--call <host>:<port>] [--no-discovery]';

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
    state = await _State.load(options.state);
  } on FormatException catch (error) {
    stderr.writeln('Can\'t read ${options.state}: ${error.message}');
    exitCode = 1;
    return;
  }
  final restarted = state.pairing != null;
  if (restarted) {
    _say('Back as the same device, from ${options.state}.');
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
    switch (command) {
      case '':
        break;
      case 'note' when rest.contains(' '):
        final at = rest.indexOf(' ');
        await device.write(
          rest.substring(0, at),
          rest.substring(at + 1).trim(),
        );
      case 'fill' when rest.isNotEmpty:
        await device.fill(rest);
      case 'file' when rest.isNotEmpty:
        await device.share(rest);
      case 'show' when rest.isNotEmpty:
        device.show(rest);
      case 'list':
        device.list();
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
  await device.close();
  exit(0);
}

const _help = '''
  note <name> <text>   adds a line to a note
  fill <name>          fills a note to the note limit
  file <path>          shares a file
  show <name>          prints a note as this device has it
  list                 lists the notes this device holds
  offline, online      leaves the network and comes back
  quit                 stops''';

void _say(String line) => stdout.writeln(line);

/// What the command line asked for.
final class _Options {
  _Options({
    required this.out,
    required this.state,
    required this.noteLimit,
    required this.fileCap,
    required this.limitsGiven,
    required this.port,
    required this.call,
    required this.discovery,
  });

  final String out;
  final String? state;
  final int noteLimit;
  final int fileCap;
  final bool limitsGiven;
  final int port;
  final (String, int)? call;
  final bool discovery;

  /// Reads [arguments], or gives null if they make no sense.
  static _Options? parse(List<String> arguments) {
    String? out;
    String? state;
    var noteLimit = EngramLimits.mostNoteLimit;
    var fileCap = 1 << 30;
    var limitsGiven = false;
    var port = 0;
    (String, int)? call;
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
        case '--state' when more:
          state = arguments[++i];
        case '--note-limit' when more:
          final given = number(
            arguments[++i],
            _leastNoteLimit,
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
          final given = arguments[++i];
          final colon = given.lastIndexOf(':');
          if (colon < 1) return null;
          final host = given.substring(0, colon);
          final at = number(given.substring(colon + 1), 1, 65535);
          if (at == null) return null;
          call = (
            host.startsWith('[') && host.endsWith(']')
                ? host.substring(1, host.length - 1)
                : host,
            at,
          );
        default:
          return null;
      }
    }
    if (out == null) return null;
    return _Options(
      out: out,
      state: state,
      noteLimit: noteLimit,
      fileCap: fileCap,
      limitsGiven: limitsGiven,
      port: port,
      call: call,
      discovery: discovery,
    );
  }
}

// --- Who is who ---

/// The other device: how it connects, signs, and writes edits.
typedef _Other = ({
  ConnectionKey connection,
  SigningKey signing,
  PeerId writer,
});

/// The engram the two devices share.
typedef _Pairing = ({
  EnsembleId engram,
  EngramKey key,
  EngramLimits limits,
  _Other other,
});

/// This device's keys and pairing: what --state keeps.
final class _State {
  _State._(this.connectionSeed, this.signingSeed, this.writer, this.pairing);

  /// Reads [path], if given and there, or makes a new device.
  static Future<_State> load(String? path) async {
    final file = path == null ? null : File(path);
    if (file == null || !await file.exists()) {
      return _State._(_random(32), _random(32), PeerId.generate(), null);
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
    if (json is! Map<String, Object?> || json['version'] != 0) {
      throw const FormatException('It isn\'t a version 0 state file.');
    }
    final pairing = json['pairing'];
    return _State._(
      _hexField(json, 'connection', 32),
      _hexField(json, 'signing', 32),
      _peerField(json, 'writer'),
      pairing is Map<String, Object?> ? _pairingFrom(pairing) : null,
    );
  }

  final Uint8List connectionSeed;
  final Uint8List signingSeed;
  final PeerId writer;
  _Pairing? pairing;

  Future<void> save(String path) async {
    final pairing = this.pairing!;
    await File(path).writeAsString(
      jsonEncode({
        'version': 0,
        'connection': _hex(connectionSeed),
        'signing': _hex(signingSeed),
        'writer': writer.toString(),
        'pairing': {
          'engram': _hex(pairing.engram.bytes),
          'keyId': _hex(pairing.key.id.bytes),
          'secret': _hex(pairing.key.secret),
          'noteLimit': pairing.limits.noteLimit,
          'fileCap': pairing.limits.fileCap,
          'other': {
            'connection': pairing.other.connection.toString(),
            'signing': _hex(pairing.other.signing.bytes),
            'writer': pairing.other.writer.toString(),
          },
        },
      }),
    );
  }

  static _Pairing _pairingFrom(Map<String, Object?> json) {
    final other = json['other'];
    if (other is! Map<String, Object?>) {
      throw const FormatException('Its pairing names no other device.');
    }
    return (
      engram: EnsembleId(_hexField(json, 'engram', 16)),
      key: EngramKey(
        KeyId(_hexField(json, 'keyId', KeyId.length)),
        _hexField(json, 'secret', 32),
      ),
      limits: _limitsFrom(json),
      other: _otherFrom(other),
    );
  }
}

/// Introduces the two devices: one makes the engram and prints a code, the
/// other pastes it and prints a reply. Null if input ends first.
Future<_Pairing?> _pair(
  _State me,
  _Options options,
  StreamIterator<String> lines,
) async {
  final connection = await ConnectionKeyPair.fromPrivateKey(me.connectionSeed);
  final signing = await SigningKeyPair.fromSeed(me.signingSeed);
  final mine = {
    'connection': connection.publicKey.toString(),
    'signing': _hex(signing.publicKey.bytes),
    'writer': me.writer.toString(),
  };
  _say(
    'Press Enter to make a new engram on this device, or paste the code '
    'the other device printed:',
  );
  if (!await lines.moveNext()) return null;
  var line = lines.current.trim();

  if (line.isEmpty) {
    final engram = EnsembleId(_random(16));
    final key = EngramKey(KeyId(_random(KeyId.length)), _random(32));
    final limits = EngramLimits(
      noteLimit: options.noteLimit,
      fileCap: options.fileCap,
    );
    _say(
      'A new engram, with a note limit of ${limits.noteLimit} bytes and a '
      'file cap of ${limits.fileCap} bytes. Its code carries the engram '
      'key, so use it only for made-up notes. Paste it into the other '
      'device:',
    );
    _say(
      _encodeCode({
        'kind': 'engram',
        'engram': _hex(engram.bytes),
        'keyId': _hex(key.id.bytes),
        'secret': _hex(key.secret),
        'noteLimit': limits.noteLimit,
        'fileCap': limits.fileCap,
        ...mine,
      }),
    );
    _say('Then paste the reply it prints:');
    while (await lines.moveNext()) {
      try {
        final reply = _decodeCode(lines.current);
        if (reply['kind'] != 'reply' ||
            !_same(_hexField(reply, 'engram', 16), engram.bytes)) {
          throw const FormatException('That isn\'t a reply to this code.');
        }
        final other = _otherFrom(reply);
        if (other.connection == connection.publicKey) {
          throw const FormatException('That is this device\'s own code.');
        }
        return (engram: engram, key: key, limits: limits, other: other);
      } on FormatException catch (error) {
        _say('${error.message} Try again:');
      }
    }
    return null;
  }

  while (true) {
    try {
      final code = _decodeCode(line);
      if (code['kind'] != 'engram') {
        throw const FormatException('That is a reply, not an engram\'s code.');
      }
      final other = _otherFrom(code);
      if (other.connection == connection.publicKey) {
        throw const FormatException('That is this device\'s own code.');
      }
      final pairing = (
        engram: EnsembleId(_hexField(code, 'engram', 16)),
        key: EngramKey(
          KeyId(_hexField(code, 'keyId', KeyId.length)),
          _hexField(code, 'secret', 32),
        ),
        limits: _limitsFrom(code),
        other: other,
      );
      if (options.limitsGiven) {
        _say(
          'The engram\'s caps come with its code; --note-limit and '
          '--file-cap are ignored.',
        );
      }
      _say('Paste this reply into the other device:');
      _say(
        _encodeCode({
          'kind': 'reply',
          'engram': _hex(pairing.engram.bytes),
          ...mine,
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
);

/// The smallest note limit the demo takes. A change costs about 20 bytes a
/// character and 95 more, against a body cap of 24 bytes a character of the
/// limit, so below about 24 a full note can't be sealed; 64 leaves room.
const _leastNoteLimit = 64;

EngramLimits _limitsFrom(Map<String, Object?> json) {
  final noteLimit = json['noteLimit'];
  final fileCap = json['fileCap'];
  if (noteLimit is! int ||
      fileCap is! int ||
      noteLimit < _leastNoteLimit ||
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

  Iterable<MapEntry<OperationId, _Held>> get merged =>
      records.entries.where((e) => e.value.merged);

  /// Merges each waiting change whose dependencies are in, until none is
  /// left that can be. Says how many were.
  int mergeWaiting() {
    var count = 0;
    var more = true;
    while (more) {
      more = false;
      for (final change in [...waiting]) {
        if (doc.importChanges([change]) == 1) {
          waiting.remove(change);
          records[change.id]!.merged = true;
          count++;
          more = true;
        }
      }
    }
    return count;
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

/// A file listed in the files note.
typedef _FileRef = ({
  Uint8List sha256,
  String hex,
  int size,
  PeerId sharer,
  String name,
});

final _fileLine = RegExp(r'^file ([0-9a-f]{64}) (\d{1,16}) (\S{1,64}) (\S+)$');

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
    final pairing = _state.pairing!;
    _signers = {
      _state.writer: (key: _signing.publicKey, standing: WriterStanding.writer),
      pairing.other.writer: (
        key: pairing.other.signing,
        standing: WriterStanding.writer,
      ),
    };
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
  late final Map<PeerId, Signer> _signers;
  late final RecordChecker _checker;
  final _budget = RecordBudget();
  final _notes = <DocumentId, _Note>{};
  final _sessions = <RecordSession>{};
  SyncPeer? _peer;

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
        policy: _OnlyThem(_engram, _pairing.other.connection),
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
    if (_options.call case (final host, final port)) {
      try {
        peer.addKnownAddress(host, port, source: AddressSource.enteredByPerson);
      } on ArgumentError catch (error) {
        _say('Can\'t call $host:$port: ${error.message}');
      }
    }
    _say(
      'Online, listening on port ${peer.port}, and looking for the other '
      'device...',
    );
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

  void _connected(Connection connection) {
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
          '! ${_labelOf(seen.document)}: the other device offered another '
          'version of an edit held here.',
        ),
        notes: this,
        files: this,
      );
    } on ArgumentError catch (error) {
      _say('Not syncing with ${connection.address.address}: ${error.message}');
      return;
    }
    _sessions.add(session);
    _say('Connected to ${connection.address.address}. Catching up...');
    unawaited(
      session.done.then((end) {
        _sessions.remove(session);
        _say('Disconnected (${end.name}).');
      }),
    );
    unawaited(_catchingUp(session));
  }

  Future<void> _catchingUp(RecordSession session) async {
    final result = await session.caughtUp;
    if (result == null || session.isEnded) return;
    if (result.complete) _inStep = true;
    _say(
      'In step${result.complete ? '' : ', as far as it could get'}: '
      '${result.bucketsDiffering} of $bucketCount buckets differed, '
      '${_count(result.notesAsked, 'note')} asked about, '
      '${result.notesWalked} walked back.',
    );
    _lookForFiles();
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
        _say('Offline: it goes once "online" meets the other device.');
      }
      return;
    }
    for (final session in [..._sessions]) {
      unawaited(_offerTo(session, note, entries));
    }
  }

  Future<void> _offerTo(
    RecordSession session,
    _Note note,
    List<OfferEntry> entries,
  ) async {
    final List<RecordAnswer> answers;
    try {
      answers = await session.offer(note.id, entries);
    } on StateError {
      _say(
        '${note.label}: not sent, the connection closed. It goes when '
        'they next meet.',
      );
      return;
    }
    for (final (i, answer) in answers.indexed) {
      _say(
        '→ ${note.label}: ${_answer(answer)}, '
        '${_size(entries[i].length)}',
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
      _say(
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
  Future<Signer?> signerOf(EnsembleId engram, PeerId writer) async =>
      engram == _engram ? _signers[writer] : null;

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
        '← ${_labelOf(header.document)}: $verdict, kept aside, not '
        'merged.',
      );
      return;
    }
    final note = _notes[header.document] ??= _Note(
      header.document,
      _state.writer,
    );
    if (note.records.containsKey(header.edit)) return;
    note.records[header.edit] = _Held(
      check.hash!,
      record,
      header.dependencies,
      merged: false,
    );
    note.waiting.add(check.change!);
    final merged = note.mergeWaiting();
    _say(
      '← ${note.label}: $verdict, ${_size(record.length)}'
      '${merged > 1 ? ', and ${merged - 1} waiting merged with it' : ''}'
      '${note.waiting.isEmpty ? '' : ', ${note.waiting.length} waiting'}.',
    );
    if (merged > 0 && note.id == _filesNote) _lookForFiles();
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
    _shared[await fileName(_key, sha256)] = (
      path: file.absolute.path,
      size: size,
    );
    final name = _safeName(file.uri.pathSegments.last, _hex(sha256));
    _say('Sharing $name, $size bytes: listing it in the files note.');
    await _edit('files', (note) {
      final line = 'file ${_hex(sha256)} $size ${_state.writer} $name';
      return (note.text.value.isEmpty ? line : '\n$line', 'lists $name');
    });
  }

  // --- Files this device fetches ---

  final _queue = <_FileRef>[];
  final _queued = <String>{};
  final _done = <String>{};
  var _fetching = false;

  /// Queues each file the files note lists that the other device shared and
  /// this one doesn't hold yet.
  void _lookForFiles() {
    final note = _notes[_filesNote];
    if (note == null) return;
    for (final line in LineSplitter.split(note.text.value)) {
      final match = _fileLine.firstMatch(line);
      if (match == null) continue;
      final hex = match[1]!;
      final PeerId sharer;
      try {
        sharer = PeerId.parse(match[3]!);
      } catch (_) {
        continue;
      }
      if (sharer == _state.writer ||
          _done.contains(hex) ||
          _queued.contains(hex)) {
        continue;
      }
      final size = int.parse(match[2]!);
      final name = _safeName(match[4]!, hex);
      if (size > _limits.fileCap) {
        _say(
          'Refused before its first byte: $name is $size bytes, over the '
          'engram\'s file cap of ${_limits.fileCap}.',
        );
        _done.add(hex);
        continue;
      }
      _queued.add(hex);
      _queue.add((
        sha256: _hexField({'h': hex}, 'h', 32),
        hex: hex,
        size: size,
        sharer: sharer,
        name: name,
      ));
    }
    unawaited(_fetchNext());
  }

  /// Fetches the files queued, one at a time.
  Future<void> _fetchNext() async {
    if (_fetching || _queue.isEmpty || _sessions.isEmpty) return;
    _fetching = true;
    final file = _queue.removeAt(0);
    try {
      await _fetch(file, _sessions.first);
    } finally {
      _fetching = false;
    }
    unawaited(_fetchNext());
  }

  Future<void> _fetch(_FileRef file, RecordSession session) async {
    final out = Directory(_options.out);
    await out.create(recursive: true);
    final there = File('${out.path}/${file.name}');
    if (await there.exists() &&
        await there.length() == file.size &&
        _same(await _hashOf(there.openRead()), file.sha256)) {
      _say('${file.name} is here already.');
      _done.add(file.hex);
      _queued.remove(file.hex);
      return;
    }
    // Named by its hash, never by a name the other device chose.
    final arrival = _Arrival(
      File('${out.path}/.${file.hex}.part'),
      file.name,
      file.size,
    );
    final held = arrival.held;
    _say(
      held > 0
          ? 'Fetching ${file.name}, ${file.size} bytes: $held held from '
                'before.'
          : 'Fetching ${file.name}, ${file.size} bytes...',
    );
    final FileResult result;
    try {
      result = await session.fetchFile((
        key: _key.id,
        sha256: file.sha256,
        size: file.size,
      ), arrival);
    } on StateError catch (error) {
      _say('${file.name} waits: ${error.message}');
      _queued.remove(file.hex);
      return;
    } finally {
      await arrival.close();
    }
    _queued.remove(file.hex);
    switch (result.outcome) {
      case FileOutcome.arrived:
        final kept = await _unused(there);
        await arrival.part.rename(kept.path);
        _done.add(file.hex);
        _say(
          '← ${file.name}: arrived, SHA-256 checked, ${file.size} bytes, '
          'in ${kept.path}.',
        );
      case FileOutcome.differs:
        await arrival.part.delete();
        _done.add(file.hex);
        _say(
          '← ${file.name}: arrived, but its SHA-256 isn\'t the one '
          'listed. Not kept.',
        );
      case FileOutcome.notHeld:
        _say(
          '${file.name}: the other device doesn\'t hold it now. Asked '
          'again when they next meet.',
        );
      case FileOutcome.appFailed:
        _done.add(file.hex);
        _say('${file.name}: couldn\'t write it to ${_options.out}.');
      case FileOutcome.ended:
        _say(
          '${file.name}: stopped with the connection, at '
          '${result.kept} bytes. It picks up there when they next meet.',
        );
      case FileOutcome.stalled ||
          FileOutcome.badPiece ||
          FileOutcome.senderFailed ||
          FileOutcome.busy:
        _say(
          '${file.name}: ${result.outcome.name}, at ${result.kept} '
          'bytes. Trying again in 5 seconds.',
        );
        Timer(const Duration(seconds: 5), _lookForFiles);
    }
  }
}

/// Where a file being fetched goes: a part file named by its hash, kept
/// across restarts so the fetch can pick up where it stopped.
final class _Arrival implements FileTarget, FileSink {
  _Arrival(this.part, this._name, this._size);

  final File part;
  final String _name;
  final int _size;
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
    if (keep > 0) {
      _say(
        'Picking up $_name at byte $keep of $_size: the bytes before '
        'were checked again.',
      );
    }
    return this;
  }

  @override
  Future<void> add(Uint8List bytes) async {
    await _file!.writeFrom(bytes);
    _written += bytes.length;
    if (_size == 0) return;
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

/// Lets in the other device, and nobody else.
final class _OnlyThem implements ConnectionPolicy {
  _OnlyThem(this._engram, this._them);

  final EnsembleId _engram;
  final ConnectionKey _them;

  @override
  Future<Standing> standingOf(EnsembleId ensemble, ConnectionKey key) async =>
      ensemble == _engram && key == _them ? Standing.member : Standing.stranger;

  @override
  Stream<ConnectionKey> membersOf(EnsembleId ensemble) =>
      Stream.fromIterable([if (ensemble == _engram) _them]);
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

/// [file], or the first of name-1, name-2... not taken.
Future<File> _unused(File file) async {
  if (!await file.exists()) return file;
  for (var i = 1; ; i++) {
    final next = File('${file.path}-$i');
    if (!await next.exists()) return next;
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
