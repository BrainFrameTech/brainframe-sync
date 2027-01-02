// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

/// A proved connection to one peer in one ensemble, as the app uses it.
///
/// Each message starts with a byte that says what it is: a ping, which keeps a
/// quiet connection alive; "ready", which the peer with the lower key sends on
/// the one connection it keeps; or a sync message, which the app sends and
/// receives. See docs/design/connection.md, decisions 6 and 9.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'byte_reader.dart';
import 'connection_key.dart';
import 'connection_policy.dart';
import 'ensemble_id.dart';
import 'handshake.dart';
import 'limits.dart';
import 'line.dart';
import 'message_channel.dart';
import 'noise.dart';
import 'secure_link.dart';

/// The largest message the app can send: the Noise maximum, less the byte
/// that says what a message is.
const maxSyncMessage = noiseMaxPlaintext - 1;

const _pingType = 0;
const _readyType = 1;
const _syncType = 2;

/// A connection to [remote] in [ensemble], whose other end is proved.
///
/// The app may send only once it is [isReady]. Until then, the other peer
/// hasn't chosen it, and it may be closed as a duplicate.
final class Connection implements MessageChannel {
  /// Takes over [line], reading it through [input] alone.
  ///
  /// If [chooses], this end has the lower key: it sends "ready" at once, and
  /// the connection is ready. Otherwise it waits for "ready" no longer than
  /// [ConnectionLimits.handshakeTime]. `onReady` is told when the connection
  /// becomes ready, and `onClosed` once when it closes. [stamp] gives a number
  /// that grows each time any connection carries a sync message.
  Connection({
    required ProvedPeer peer,
    required this.standing,
    required Line line,
    required ByteReader input,
    required bool chooses,
    required this._onReady,
    required this._onClosed,
    required int Function() stamp,
    this.limits = const ConnectionLimits(),
  }) : _peer = peer,
       _stamp = stamp,
       lastSync = stamp(),
       address = line.address,
       _chooses = chooses,
       _link = SecureLink(line: line, input: input, session: peer.session) {
    _markIdleLater();
    _pinger = Timer(limits.pingInterval, _sendPing);
    if (chooses) {
      _isReady = true;
      unawaited(_send([_readyType]).catchError((Object _) {}));
    } else {
      _readyDeadline = Timer(limits.handshakeTime, _lose);
    }
    unawaited(_read());
  }

  final ProvedPeer _peer;
  final bool _chooses;
  final void Function(Connection) _onReady;
  final void Function(Connection) _onClosed;
  final SecureLink _link;
  final int Function() _stamp;

  /// The limits applied.
  final ConnectionLimits limits;

  /// Where the other end is.
  final InternetAddress address;

  /// What the app said about the other peer when it was last asked.
  Standing standing;

  /// The stamp from when it opened or last carried a sync message, so of
  /// several connections, the lowest has been quiet longest.
  int lastSync;

  Timer? _pinger;
  Timer? _readyDeadline;
  Timer? _silenceTimer;
  Timer? _idleTimer;
  var _isReady = false;
  var _isIdle = false;
  var _pinging = false;
  final _closed = Completer<void>();

  // The one message read but not yet taken, and whoever waits for it.
  Uint8List? _waiting;
  Completer<void>? _taken;
  Completer<Uint8List?>? _receiver;

  /// The ensemble the connection is for.
  EnsembleId get ensemble => _peer.ensemble;

  /// This device's key for that ensemble.
  ConnectionKeyPair get local => _peer.local;

  /// The other peer's key.
  ConnectionKey get remote => _peer.remote;

  /// The handshake both ends share, the same at each end.
  List<int> get handshakeHash => _peer.session.handshakeHash;

  /// Whether the app may send.
  bool get isReady => _isReady;

  /// Whether it has gone [ConnectionLimits.idleTime] without a sync message.
  bool get isIdle => _isIdle;

  /// Whether it has closed.
  bool get isClosed => _closed.isCompleted;

  /// How many messages, pings included, have not yet left.
  int get unsent => _link.unsent;

  /// Completes when it closes, from either end.
  Future<void> get done => _closed.future;

  /// Sends [message], at most [maxSyncMessage] bytes, once it [isReady].
  ///
  /// Completes once the message has left, and throws a [StateError] if the
  /// connection isn't ready or closes first, or if
  /// [ConnectionLimits.unsentMessages] haven't left yet: await each send, or
  /// wait for [unsent] to fall.
  @override
  Future<void> send(List<int> message) {
    if (message.length > maxSyncMessage) {
      throw ArgumentError.value(
        message.length,
        'message',
        'must be at most $maxSyncMessage bytes long',
      );
    }
    if (isClosed) throw StateError('The connection has closed.');
    if (!_isReady) throw StateError('The connection is not ready.');
    if (unsent >= limits.unsentMessages) {
      throw StateError('Too many messages have not left yet.');
    }
    _synced();
    return _send([_syncType, ...message]);
  }

  /// The next sync message, or null once the connection has closed.
  ///
  /// Only one call can wait at a time. Nothing more is read until it is
  /// called, so a slow app holds up the other peer rather than filling memory.
  @override
  Future<Uint8List?> receive() {
    if (_receiver != null) throw StateError('Already waiting for a message.');
    final waiting = _waiting;
    if (waiting != null) {
      _waiting = null;
      _taken!.complete();
      return Future.value(waiting);
    }
    if (isClosed) return Future.value();
    return (_receiver = Completer<Uint8List?>()).future;
  }

  /// Whether it closed without this device deciding to close it: the other
  /// end closed it, it went silent, it broke the protocol, "ready" never came,
  /// or it gave up its place.
  bool get wasLost => _wasLost;
  var _wasLost = false;

  /// Closes the connection at once, on purpose: nothing calls again for it.
  @override
  void close() {
    if (isClosed) return;
    _closed.complete();
    _pinger?.cancel();
    _readyDeadline?.cancel();
    _silenceTimer?.cancel();
    _idleTimer?.cancel();
    _link.close();
    _waiting = null;
    if (!(_taken?.isCompleted ?? true)) _taken!.complete();
    final receiver = _receiver;
    _receiver = null;
    receiver?.complete();
    _onClosed(this);
  }

  /// Closes it, as [wasLost], to give its place to another.
  void giveUpPlace() => _lose();

  /// Closes it as lost, not on purpose, so that the manager calls again for
  /// it. Every ending this device didn't choose comes through here.
  void _lose() {
    if (isClosed) return;
    _wasLost = true;
    close();
  }

  Future<void> _send(List<int> message) {
    _pinger?.cancel();
    if (!isClosed) _pinger = Timer(limits.pingInterval, _sendPing);
    return _link.send(message);
  }

  Future<void> _read() async {
    while (!isClosed) {
      _silenceTimer = Timer(limits.silence, _lose);
      final message = await _link.receive();
      _silenceTimer?.cancel();
      // Closed while it was being read: the manager has let it go already.
      if (isClosed) return;
      if (message == null || message.isEmpty) return _lose();
      switch (message[0]) {
        case _pingType when message.length == 1:
          continue;
        case _readyType when message.length == 1 && !_chooses && !_isReady:
          _isReady = true;
          _readyDeadline?.cancel();
          _onReady(this);
        case _syncType when _isReady:
          _synced();
          await _deliver(Uint8List.sublistView(message, 1));
        default:
          // Anything else breaks the protocol: an unknown type, "ready" from
          // the peer that should send it or sent twice, a sync before ready.
          return _lose();
      }
    }
  }

  /// Hands [message] to the app, waiting until it is taken. The silence
  /// clock doesn't run meanwhile.
  Future<void> _deliver(Uint8List message) async {
    final receiver = _receiver;
    if (receiver != null) {
      _receiver = null;
      receiver.complete(message);
      return;
    }
    _waiting = message;
    final taken = _taken = Completer<void>();
    await taken.future;
  }

  /// Sent after [ConnectionLimits.pingInterval] without sending anything.
  void _sendPing() {
    if (_pinging) {
      // One ping at a time, so they never pile up behind a stalled send.
      _pinger = Timer(limits.pingInterval, _sendPing);
      return;
    }
    _pinging = true;
    unawaited(
      _send([_pingType]).then<void>(
        (_) => _pinging = false,
        onError: (Object _) => _pinging = false,
      ),
    );
  }

  void _synced() {
    lastSync = _stamp();
    _markIdleLater();
  }

  void _markIdleLater() {
    _isIdle = false;
    _idleTimer?.cancel();
    if (!isClosed) _idleTimer = Timer(limits.idleTime, () => _isIdle = true);
  }
}
