// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:async';
import 'dart:typed_data';

import 'byte_reader.dart';
import 'line.dart';
import 'noise.dart';

/// Encrypted messages over a [Line] whose other end is proved.
///
/// Each message goes out as a 2-byte length, then the encrypted message, at
/// most [noiseMaxMessage] bytes. Anything that can't be read ends the link: a
/// length too short to hold a tag, a message that fails to decrypt, or the line
/// ending.
final class SecureLink {
  /// Sends and receives over a line, reading through its input alone, with
  /// the session from the handshake.
  SecureLink({
    required this._line,
    required this._input,
    required this._session,
  });

  final Line _line;
  final ByteReader _input;
  final NoiseSession _session;
  Future<void> _sent = Future.value();
  var _unsent = 0;
  final _closed = Completer<void>();

  /// Completes when the link ends, from either side.
  Future<void> get done => _closed.future;

  /// Whether the link has ended.
  bool get isClosed => _closed.isCompleted;

  /// How many sends have not yet completed.
  int get unsent => _unsent;

  /// Sends [message], at most [noiseMaxPlaintext] bytes.
  ///
  /// Messages go out in the order sent. Each waits until the one before it has
  /// left, so a peer that stops reading holds up the sender rather than
  /// filling memory. Completes once the message has left, and throws a
  /// [StateError] if the link ends first.
  Future<void> send(List<int> message) {
    if (message.length > noiseMaxPlaintext) {
      throw ArgumentError.value(
        message.length,
        'message',
        'must be at most $noiseMaxPlaintext bytes long',
      );
    }
    final previous = _sent;
    _unsent++;
    final sending = () async {
      // Ending the link frees sends that wait on a peer that stopped reading.
      await Future.any([previous, done]);
      if (isClosed) throw StateError('The link has ended.');
      final sealed = await _session.encrypt(message);
      _line.add([sealed.length >> 8, sealed.length & 0xff]);
      _line.add(sealed);
      await Future.any([_line.flush(), done]);
      if (isClosed) throw StateError('The link has ended.');
    }();
    // A failed send ends the link, but doesn't stop the next one failing too.
    _sent = sending.then((_) {}, onError: (Object _) => close());
    unawaited(_sent.whenComplete(() => _unsent--));
    return sending;
  }

  /// The next message, or null once the link has ended.
  ///
  /// Only one call can wait at a time.
  Future<Uint8List?> receive() async {
    if (isClosed) return null;
    final header = await _input.read(2);
    if (header == null) return _end();
    final length = header[0] << 8 | header[1];
    if (length < noiseTagLength) return _end();
    final sealed = await _input.read(length);
    if (sealed == null) return _end();
    try {
      return await _session.decrypt(sealed);
    } on NoiseException {
      return _end();
    }
  }

  /// Ends the link at once.
  void close() {
    if (isClosed) return;
    _closed.complete();
    _line.destroy();
    unawaited(_input.cancel());
  }

  Null _end() {
    close();
    return null;
  }
}
