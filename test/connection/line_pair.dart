// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:async';
import 'dart:io';

import 'package:brainframe_sync/src/connection/line.dart';

/// Two [Line]s joined to each other, as a socket's two ends are, the first
/// at [first] and the second at [second]. Each sees the other's address.
///
/// With [latency], everything sent, and the end of the line, takes that long
/// to reach the other end. Make them inside a test's fakeAsync, so their
/// streams run on the fake clock.
(PairedLine, PairedLine) linePair({
  String first = '10.0.0.1',
  String second = '10.0.0.2',
  Duration? latency,
}) {
  final a = PairedLine._(InternetAddress(second), latency);
  final b = PairedLine._(InternetAddress(first), latency);
  a._other = b;
  b._other = a;
  return (a, b);
}

/// One end of a [linePair].
final class PairedLine implements Line {
  PairedLine._(this.address, this._latency);

  final Duration? _latency;

  late final PairedLine _other;
  final _incoming = StreamController<List<int>>();
  var destroyed = false;

  /// Whether what this end sends is dropped, as on a network that has gone
  /// quiet without either end closing.
  var silenced = false;

  /// Whether [flush] never completes, as for a peer that stops reading.
  var stalled = false;

  /// The other end's address.
  @override
  final InternetAddress address;

  @override
  Stream<List<int>> get input => _incoming.stream;

  @override
  void add(List<int> data) {
    if (destroyed || silenced) return;
    final copy = List.of(data);
    _later(() {
      if (!_other.destroyed) _other._incoming.add(copy);
    });
  }

  void _later(void Function() deliver) {
    final latency = _latency;
    if (latency == null) {
      deliver();
    } else {
      Timer(latency, deliver);
    }
  }

  @override
  Future<void> flush() => stalled ? Completer<void>().future : Future.value();

  @override
  void close() => destroy();

  @override
  void destroy() {
    if (destroyed) return;
    destroyed = true;
    unawaited(_incoming.close());
    _later(_other.destroy);
  }
}
