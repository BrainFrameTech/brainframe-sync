// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:typed_data';

/// Names the ensemble that an engram's peers belong to.
///
/// The protocol draft doesn't fix its format yet, so the app supplies it as
/// opaque bytes. It is never sent: both ends of a call mix it into the
/// handshake, which fails if they differ.
final class EnsembleId {
  /// Wraps [bytes], from [minLength] to [maxLength] of them.
  EnsembleId(List<int> bytes)
    : bytes = Uint8List.fromList(bytes).asUnmodifiableView() {
    if (bytes.length < minLength || bytes.length > maxLength) {
      throw ArgumentError.value(
        bytes.length,
        'bytes',
        'must be from $minLength to $maxLength bytes long',
      );
    }
  }

  /// The fewest bytes an ID can have.
  static const minLength = 1;

  /// The most bytes an ID can have, so its length fits in one byte with room
  /// to spare.
  static const maxLength = 64;

  /// The ID's bytes, which can't be changed.
  final Uint8List bytes;

  @override
  bool operator ==(Object other) {
    if (other is! EnsembleId || other.bytes.length != bytes.length) {
      return false;
    }
    for (var i = 0; i < bytes.length; i++) {
      if (other.bytes[i] != bytes[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hashAll(bytes);

  @override
  String toString() =>
      'EnsembleId(${bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join()})';
}
