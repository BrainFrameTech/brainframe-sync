// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:async';
import 'dart:io';

import 'package:brainframe_sync/src/connection/byte_reader.dart';
import 'package:brainframe_sync/src/connection/line.dart';

/// A [Line] in memory. The other end writes with [send] and reads [replies].
final class FakeLine implements Line {
  FakeLine(String address, {this.flushes = true})
    : address = InternetAddress(address) {
    _incoming = StreamController<List<int>>(onListen: () => listened = true);
  }

  @override
  final InternetAddress address;

  /// Whether [flush] ever completes, as it doesn't for a peer that stops
  /// reading.
  final bool flushes;

  late final StreamController<List<int>> _incoming;
  final _outgoing = StreamController<List<int>>();
  final added = <List<int>>[];
  var listened = false;
  var destroyed = false;

  /// What this line's owner sent, as the other end reads it.
  late final replies = ByteReader(_outgoing.stream);

  /// Sends [data] from the other end.
  void send(List<int> data) {
    if (!_incoming.isClosed) _incoming.add(data);
  }

  /// The other end hangs up.
  void hangUp() => unawaited(_incoming.close());

  @override
  Stream<List<int>> get input => _incoming.stream;

  @override
  void add(List<int> data) {
    if (destroyed) return;
    added.add(data);
    _outgoing.add(data);
  }

  @override
  Future<void> flush() => flushes ? Future.value() : Completer<void>().future;

  @override
  void close() => destroy();

  @override
  void destroy() {
    if (destroyed) return;
    destroyed = true;
    unawaited(_incoming.close());
    unawaited(_outgoing.close());
  }
}
