// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

import 'package:brainframe_sync/src/connection/connection.dart'
    show maxSyncMessage;
import 'package:brainframe_sync/src/connection/message_channel.dart';

/// One end of a channel held in memory. Each end counts what it sends, and
/// may hold its sends until a test lets them go.
final class MemoryChannel implements MessageChannel {
  MemoryChannel._();

  /// Two ends joined.
  static (MemoryChannel, MemoryChannel) pair() {
    final a = MemoryChannel._();
    final b = MemoryChannel._();
    a._other = b;
    b._other = a;
    return (a, b);
  }

  late final MemoryChannel _other;
  final _inbox = Queue<Uint8List>();
  Completer<Uint8List?>? _waiter;
  var closed = false;

  /// Every message sent, in order.
  final sent = <Uint8List>[];

  /// While set, each send waits for one release.
  Gate? gate;

  int get bytesSent => sent.fold(0, (sum, m) => sum + m.length);

  @override
  Future<void> send(List<int> message) async {
    if (closed) throw StateError('closed');
    // As a connection does.
    if (message.length > maxSyncMessage) {
      throw ArgumentError.value(message.length, 'message', 'too long');
    }
    await gate?.pass();
    if (closed) throw StateError('closed');
    final copy = Uint8List.fromList(message);
    sent.add(copy);
    scheduleMicrotask(() => _other._deliver(copy));
  }

  void _deliver(Uint8List message) {
    if (closed) return;
    if (_waiter case final waiter?) {
      _waiter = null;
      waiter.complete(message);
    } else {
      _inbox.add(message);
    }
  }

  @override
  Future<Uint8List?> receive() {
    if (_inbox.isNotEmpty) return Future.value(_inbox.removeFirst());
    if (closed) return Future.value();
    return (_waiter = Completer()).future;
  }

  @override
  void close() {
    if (closed) return;
    closed = true;
    _waiter?.complete(null);
    _waiter = null;
    _other.close();
  }
}

/// Lets sends through one at a time.
final class Gate {
  final _waiting = Queue<Completer<void>>();
  var _credit = 0;

  Future<void> pass() {
    if (_credit > 0) {
      _credit--;
      return Future.value();
    }
    final waiter = Completer<void>();
    _waiting.add(waiter);
    return waiter.future;
  }

  void release([int count = 1]) {
    for (var i = 0; i < count; i++) {
      if (_waiting.isNotEmpty) {
        _waiting.removeFirst().complete();
      } else {
        _credit++;
      }
    }
  }
}
