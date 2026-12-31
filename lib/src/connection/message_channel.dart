// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:typed_data';

/// What sync needs of a connection: messages each way, and a way to end it.
/// A [Connection] is one; tests use others.
abstract interface class MessageChannel {
  /// Sends [message], completing once it has left.
  Future<void> send(List<int> message);

  /// The next message, or null once the channel has closed. Only one call
  /// can wait at a time.
  Future<Uint8List?> receive();

  /// Closes it at once.
  void close();
}
