// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:async';
import 'dart:typed_data';

/// Reads exact numbers of bytes from a stream of chunks, such as a socket.
///
/// It holds at most the bytes asked for plus one chunk, so the other end can't
/// make it store more by sending more.
final class ByteReader {
  /// Reads from [input], which this reader takes over.
  ByteReader(Stream<List<int>> input) : _chunks = StreamIterator(input);

  final StreamIterator<List<int>> _chunks;
  Uint8List _held = Uint8List(0);
  var _busy = false;

  /// The next [count] bytes, or null if the stream ends first. A stream that
  /// fails, such as a socket the other end reset, counts as ended.
  ///
  /// Only one read can wait at a time.
  Future<Uint8List?> read(int count) async {
    if (_busy) throw StateError('A read is already waiting.');
    _busy = true;
    try {
      final parts = <Uint8List>[];
      var have = 0;
      while (true) {
        if (_held.isNotEmpty) {
          final take = _held.length < count - have
              ? _held.length
              : count - have;
          parts.add(Uint8List.sublistView(_held, 0, take));
          _held = Uint8List.sublistView(_held, take);
          have += take;
        }
        if (have == count) {
          final result = Uint8List(count);
          var at = 0;
          for (final part in parts) {
            result.setAll(at, part);
            at += part.length;
          }
          return result;
        }
        try {
          if (!await _chunks.moveNext()) return null;
        } on Object {
          return null;
        }
        final chunk = _chunks.current;
        _held = chunk is Uint8List ? chunk : Uint8List.fromList(chunk);
      }
    } finally {
      _busy = false;
    }
  }

  /// Stops reading, and lets the stream's source know.
  Future<void> cancel() => _chunks.cancel();
}
