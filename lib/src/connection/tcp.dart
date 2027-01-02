// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

/// Calls over TCP: a [Line] on a socket, a listener for calls, and a dialer.
library;

import 'dart:async';
import 'dart:io';

import 'byte_reader.dart';
import 'doorkeeper.dart';
import 'handshake.dart';
import 'knock.dart';
import 'limits.dart';
import 'line.dart';
import 'secure_link.dart';

/// A [Line] on a TCP socket.
final class SocketLine implements Line {
  /// Wraps [socket], which this line takes over.
  SocketLine(this._socket) : address = _socket.remoteAddress {
    // A reset or failed write shows up here. The input ends too, which is how
    // the layers above find out, so the error itself is not needed.
    unawaited(_socket.done.then<void>((_) {}, onError: (Object _) {}));
    try {
      _socket.setOption(SocketOption.tcpNoDelay, true);
    } on SocketException {
      // Only a little slower without it.
    }
  }

  final Socket _socket;

  // Kept, because the socket stops reporting it once it is destroyed.
  @override
  final InternetAddress address;

  @override
  Stream<List<int>> get input => _socket;

  @override
  void add(List<int> data) {
    try {
      _socket.add(data);
    } on StateError {
      // Already closed. The input has ended, or soon will.
    }
  }

  @override
  Future<void> flush() => _socket.flush();

  @override
  void close() =>
      unawaited(_socket.close().then<void>((_) {}, onError: (Object _) {}));

  @override
  void destroy() => _socket.destroy();
}

/// Listens for calls, and hands each to a [CallAnswerer], such as a
/// [Doorkeeper].
final class CallListener {
  CallListener._(this._server, this._answerer) {
    _server.listen(
      (socket) {
        final SocketLine line;
        try {
          line = SocketLine(socket);
        } on SocketException {
          // Gone before it could be taken, so its address can't be read.
          socket.destroy();
          return;
        }
        _answerer.admit(line);
      },
      // One failed accept must not stop the others.
      onError: (Object _) {},
    );
  }

  /// Listens on [port] of [address] for calls, which [answerer] answers.
  ///
  /// A [port] of 0 lets the system choose a free one, which [port] then
  /// reports. Whoever announces it decides whether to keep it the same.
  static Future<CallListener> bind({
    required CallAnswerer answerer,
    InternetAddress? address,
    int port = 0,
  }) async {
    final server = await ServerSocket.bind(
      address ?? InternetAddress.anyIPv4,
      port,
    );
    return CallListener._(server, answerer);
  }

  final ServerSocket _server;
  final CallAnswerer _answerer;

  /// The port calls arrive on.
  int get port => _server.port;

  /// Stops listening, and closes the [CallAnswerer].
  Future<void> close() async {
    _answerer.close();
    await _server.close();
  }
}

/// Calls the [targets] at [port] of [address], as [callPeer] does.
///
/// Returns the proved peer and a link to it, or null if the call fails for any
/// reason. The whole call, including connecting, must finish within [timeout].
/// Throws an [ArgumentError], having closed the socket, if no target names a
/// peer other than itself, or too many do.
Future<({ProvedPeer peer, SecureLink link})?> dialPeer({
  required InternetAddress address,
  required int port,
  required Iterable<KnockTarget> targets,
  Duration timeout = ConnectionLimits.defaultHandshakeTime,
}) async {
  final started = Stopwatch()..start();
  // Made first: the other side gives a caller only so long for it.
  final knock = await Knock.start(targets);
  final line = await connectTcp(address, port, timeout: timeout);
  if (line == null) return null;
  final call = await callOver(
    line,
    targets: targets,
    timeout: timeout - started.elapsed,
    knock: knock,
  );
  if (call == null) return null;
  return (
    peer: call.peer,
    link: SecureLink(
      line: call.line,
      input: call.input,
      session: call.peer.session,
    ),
  );
}

/// Opens a TCP [Line] to [port] of [address], or returns null if it can't
/// within [timeout].
Future<Line?> connectTcp(
  InternetAddress address,
  int port, {
  Duration timeout = ConnectionLimits.defaultHandshakeTime,
}) async {
  try {
    return SocketLine(await Socket.connect(address, port, timeout: timeout));
  } on SocketException {
    return null;
  }
}

/// A call this device made, whose other end has proved itself. Whoever
/// receives it owns the [line], and reads from it through [input] alone.
typedef PlacedCall = ({ProvedPeer peer, Line line, ByteReader input});

/// Calls the [targets] over [line], as [callPeer] does, within [timeout].
///
/// Returns null, having ended the line, if the call fails for any reason.
/// Throws an [ArgumentError], having ended the line, if no target names a
/// peer other than itself, or too many do.
Future<PlacedCall?> callOver(
  Line line, {
  required Iterable<KnockTarget> targets,
  Duration timeout = ConnectionLimits.defaultHandshakeTime,
  Knock? knock,
}) async {
  final deadline = Timer(timeout, line.destroy);
  final input = ByteReader(line.input);
  try {
    final peer = await callPeer(
      input: input,
      output: line,
      targets: targets,
      knock: knock,
    );
    if (peer == null || !deadline.isActive) {
      line.destroy();
      return null;
    }
    return (peer: peer, line: line, input: input);
  } catch (_) {
    line.destroy();
    rethrow;
  } finally {
    deadline.cancel();
  }
}
