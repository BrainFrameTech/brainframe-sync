// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:typed_data';

import 'package:brainframe_sync/brainframe_sync.dart';
import 'package:test/test.dart';

void main() {
  // The wire format relies on both of these: records carry a whole change as
  // bytes, and an edit ID in a record's header has to match the one inside.
  test('a change survives a round trip through bytes', () {
    final author = PeerId.generate();
    final first = OperationId(author, HybridLogicalClock(l: 1, c: 0));
    final second = OperationId(author, HybridLogicalClock(l: 2, c: 7));
    final change = Change.fromPayloadBytes(
      id: second,
      deps: {first},
      author: author,
      payloadBytes: Uint8List.fromList([1, 2, 3]),
    );

    final decoded = Change.fromBytes(change.toBytes());

    expect(decoded.id, second);
    expect(decoded.deps, {first});
    expect(decoded.author, author);
    expect(decoded.payloadBytes(), [1, 2, 3]);
  });

  test('an operation ID is 24 bytes', () {
    final id = OperationId(PeerId.generate(), HybridLogicalClock(l: 1, c: 0));
    expect(id.toUint8List(), hasLength(24));
  });
}
