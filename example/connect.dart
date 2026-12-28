// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

// Connects two devices on the same network, which you introduce by hand, and
// lets you type messages between them. Run it on both:
//
//   dart run example/connect.dart
//
// Each prints its connection key. Paste each one into the other device. They
// find each other, prove who they are, and connect; each line you type then
// goes to the other. Ctrl+C stops.
//
// Without discovery, as between networks, give one a fixed port and the
// other its address:
//
//   dart run example/connect.dart --port 7400 --no-discovery
//   dart run example/connect.dart --call 192.0.2.7:7400 --no-discovery
//
// The address may be a host name, and an IPv6 one goes in brackets, as in
// [2001:db8::7]:7400.
//
// It sends only what you type. It is a demo of connecting, not of syncing.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:brainframe_sync/brainframe_sync.dart';

/// Both devices use this ensemble. A real one would come from the app.
final _ensemble = EnsembleId(utf8.encode('brainframe-sync connect demo'));

const _usage =
    'Usage: connect.dart [--port <port>] [--call <host>:<port>] '
    '[--no-discovery]';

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
  final key = await ConnectionKeyPair.generate();
  stdout
    ..writeln('This device: ${key.publicKey}')
    ..write('Paste the other device\'s key: ');

  ConnectionKey? other;
  while (other == null) {
    if (!await lines.moveNext()) return;
    try {
      other = ConnectionKey.parse(lines.current);
      if (other == key.publicKey) {
        other = null;
        stdout.write('That is this device. The other one\'s key: ');
      }
    } on FormatException catch (error) {
      stdout.write('${error.message} Try again: ');
    }
  }

  final connections = <Connection>{};
  final peer = await SyncPeer.start(
    engrams: () => [(ensemble: _ensemble, key: key)],
    policy: _OnlyThem(other),
    discovery: options.discovery ? MdnsDiscovery() : null,
    onConnection: (connection) {
      connections.add(connection);
      stdout.writeln('Connected to ${connection.address.address}.');
      unawaited(_show(connection, connections));
    },
    onAppError: (error, _) => stderr.writeln('The policy failed: $error'),
    onDiscoveryError: (error) => stderr.writeln('Discovery: $error'),
    port: options.port,
  );
  if (options.call case (final host, final port)) {
    try {
      peer.addKnownAddress(host, port, source: AddressSource.enteredByPerson);
    } on ArgumentError catch (error) {
      stderr.writeln('Can\'t call $host:$port: ${error.message}');
      await peer.close();
      exitCode = 64;
      return;
    }
  }
  stdout.writeln(
    'Listening on port ${peer.port}, and looking for the other device...',
  );

  unawaited(
    ProcessSignal.sigint.watch().first.then((_) async {
      await peer.close();
      exit(0);
    }),
  );

  while (await lines.moveNext()) {
    if (connections.isEmpty) {
      stdout.writeln('Not connected yet.');
      continue;
    }
    var message = utf8.encode(lines.current);
    if (message.length > maxSyncMessage) {
      message = message.sublist(0, maxSyncMessage);
    }
    for (final connection in [...connections]) {
      try {
        await connection.send(message);
      } on StateError catch (error) {
        stdout.writeln('Not sent: ${error.message}');
      }
    }
  }
  await peer.close();
}

/// What the command line asked for.
final class _Options {
  _Options(this.port, this.call, this.discovery);

  final int port;
  final (String, int)? call;
  final bool discovery;

  /// Reads [arguments], or gives null if they make no sense.
  static _Options? parse(List<String> arguments) {
    var port = 0;
    (String, int)? call;
    var discovery = true;
    for (var i = 0; i < arguments.length; i++) {
      switch (arguments[i]) {
        case '--no-discovery':
          discovery = false;
        case '--port' when i + 1 < arguments.length:
          final given = int.tryParse(arguments[++i]);
          if (given == null || given < 0 || given > 65535) return null;
          port = given;
        case '--call' when i + 1 < arguments.length:
          final given = arguments[++i];
          final colon = given.lastIndexOf(':');
          if (colon < 1) return null;
          final host = given.substring(0, colon);
          final number = int.tryParse(given.substring(colon + 1));
          if (number == null) return null;
          call = (
            host.startsWith('[') && host.endsWith(']')
                ? host.substring(1, host.length - 1)
                : host,
            number,
          );
        default:
          return null;
      }
    }
    return _Options(port, call, discovery);
  }
}

/// Prints what arrives on [connection] until it closes.
Future<void> _show(Connection connection, Set<Connection> open) async {
  while (true) {
    final message = await connection.receive();
    if (message == null) break;
    stdout.writeln('> ${utf8.decode(message, allowMalformed: true)}');
  }
  open.remove(connection);
  stdout.writeln('Disconnected. Waiting for the other device again...');
}

/// Lets in the other device, and nobody else.
final class _OnlyThem implements ConnectionPolicy {
  _OnlyThem(this._them);

  final ConnectionKey _them;

  @override
  Future<Standing> standingOf(EnsembleId ensemble, ConnectionKey key) async =>
      ensemble == _ensemble && key == _them
      ? Standing.member
      : Standing.stranger;

  @override
  Stream<ConnectionKey> membersOf(EnsembleId ensemble) =>
      Stream.fromIterable([if (ensemble == _ensemble) _them]);
}
