// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'package:brainframe_sync/src/connection/ensemble_id.dart';
import 'package:test/test.dart';

void main() {
  test('an ID is from 1 to 64 bytes long', () {
    expect(() => EnsembleId(const []), throwsArgumentError);
    expect(() => EnsembleId(List.filled(65, 1)), throwsArgumentError);
    expect(EnsembleId(const [7]).bytes, [7]);
    expect(EnsembleId(List.filled(64, 1)).bytes, hasLength(64));
  });

  test('IDs with the same bytes are equal', () {
    expect(EnsembleId(const [1, 2]), EnsembleId(const [1, 2]));
    expect(
      EnsembleId(const [1, 2]).hashCode,
      EnsembleId(const [1, 2]).hashCode,
    );
    expect(EnsembleId(const [1, 2]), isNot(EnsembleId(const [1, 3])));
    expect(EnsembleId(const [1, 2]), isNot(EnsembleId(const [1, 2, 3])));
    expect(EnsembleId(const [1]), isNot(Object()));
    expect('${EnsembleId(const [1, 171])}', 'EnsembleId(01ab)');
  });

  test('an ID does not change with the list it came from', () {
    final source = [1, 2];
    final id = EnsembleId(source);
    source[0] = 9;
    expect(id.bytes, [1, 2]);
    expect(() => id.bytes[0] = 9, throwsUnsupportedError);
  });
}
