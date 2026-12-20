// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

// Runs our handshake against snow, an established Noise implementation in Rust,
// with new random keys each time. Needs Rust 1.87 or later. Run from the
// repository root:
//
//   make interop
//
// It is not part of CI, because the published test vectors are. Run it after
// changing lib/src/connection/noise.dart.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:brainframe_sync/src/connection/connection_key.dart';
import 'package:brainframe_sync/src/connection/noise.dart';

const _rounds = 20;
const _crate = 'tool/noise_interop';

Future<void> main() async {
  final build = await Process.start('cargo', [
    'build',
    '--quiet',
    '--locked',
    '--manifest-path',
    '$_crate/Cargo.toml',
  ], mode: ProcessStartMode.inheritStdio);
  if (await build.exitCode != 0) exit(1);

  for (var round = 0; round < _rounds; round++) {
    await _ourCall().timeout(const Duration(seconds: 30));
    await _theirCall().timeout(const Duration(seconds: 30));
  }
  stdout.writeln('ok: $_rounds calls each way, to and from snow');
}

Future<void> _ourCall() async {
  final us = await ConnectionKeyPair.generate();
  final them = await ConnectionKeyPair.generate();
  final prologue = _randomBytes(40);
  final partner = await _Partner.start([
    'answer',
    _hex(await them.extractPrivateKey()),
    _hex(prologue),
  ]);
  final call = await IkInitiator.start(
    local: us,
    remote: them.publicKey,
    prologue: prologue,
  );
  partner.send(call.message);
  final (:session, payload: _) = await call.finish(await partner.receive());
  await _compare(partner, session, us.publicKey);
}

Future<void> _theirCall() async {
  final us = await ConnectionKeyPair.generate();
  final them = await ConnectionKeyPair.generate();
  final prologue = _randomBytes(40);
  final partner = await _Partner.start([
    'call',
    _hex(await them.extractPrivateKey()),
    _hex(prologue),
    '${us.publicKey}',
  ]);
  final call = await IkResponder.read(
    local: us,
    prologue: prologue,
    message: await partner.receive(),
  );
  _check(call.caller == them.publicKey, 'the caller is the one expected');
  final (:session, :message) = await call.answer();
  partner.send(message);
  await _compare(partner, session, us.publicKey);
}

/// Checks that both ends agree, then sends messages there and back.
Future<void> _compare(
  _Partner partner,
  NoiseSession session,
  ConnectionKey us,
) async {
  _check(
    _hex(await partner.receive()) == _hex(session.handshakeHash),
    'both ends have the same handshake hash',
  );
  _check(_hex(await partner.receive()) == '$us', 'snow knows our key');
  for (final size in [0, 1, 1000, noiseMaxPlaintext]) {
    final content = _randomBytes(size);
    partner.send(await session.encrypt(content));
    final echo = await session.decrypt(await partner.receive());
    _check(_hex(echo) == _hex(content), '$size bytes came back unchanged');
  }
  await partner.close();
}

/// The Rust program, as a source and destination of messages.
final class _Partner {
  _Partner._(this._process)
    : _lines = StreamIterator(
        _process.stdout
            .transform(ascii.decoder)
            .transform(const LineSplitter()),
      );

  static Future<_Partner> start(List<String> arguments) async {
    final process = await Process.start(
      '$_crate/target/debug/noise_interop${Platform.isWindows ? '.exe' : ''}',
      arguments,
    );
    unawaited(process.stderr.pipe(stderr).catchError((_) {}));
    return _Partner._(process);
  }

  final Process _process;
  final StreamIterator<String> _lines;

  void send(List<int> message) => _process.stdin.writeln(_hex(message));

  Future<Uint8List> receive() async {
    _check(await _lines.moveNext(), 'snow accepted our message');
    final text = _lines.current;
    return Uint8List.fromList([
      for (var i = 0; i < text.length; i += 2)
        int.parse(text.substring(i, i + 2), radix: 16),
    ]);
  }

  Future<void> close() async {
    await _process.stdin.close();
    // Reading to the end also lets this program exit.
    _check(!await _lines.moveNext(), 'snow sent nothing more');
    _check(await _process.exitCode == 0, 'snow finished without an error');
  }
}

void _check(bool passed, String what) {
  if (passed) return;
  stderr.writeln('FAILED: $what');
  exit(1);
}

final _random = Random.secure();

Uint8List _randomBytes(int length) =>
    Uint8List.fromList([for (var i = 0; i < length; i++) _random.nextInt(256)]);

String _hex(List<int> bytes) =>
    bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
