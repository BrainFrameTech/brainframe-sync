// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:io';

/// One end of a byte connection to another device, such as a TCP socket.
///
/// The layer above never sees the socket itself, so tests can use anything.
abstract interface class Line implements Sink<List<int>> {
  /// Where the other end is.
  InternetAddress get address;

  /// The bytes the other end sends. Listened to once.
  Stream<List<int>> get input;

  /// Sends [data]. It may wait in a buffer until [flush] completes.
  @override
  void add(List<int> data);

  /// Completes once what [add] was given has been handed on. A line whose
  /// other end stops reading never completes it.
  Future<void> flush();

  /// Closes the line gracefully, once what was added is sent.
  @override
  void close();

  /// Ends the line at once, dropping anything not yet sent.
  void destroy();
}

/// Whatever answers the calls that arrive, such as a listener's.
abstract interface class CallAnswerer {
  /// Takes a call that has just arrived on [line].
  void admit(Line line);

  /// Stops answering, and ends every call not yet answered.
  void close();
}
