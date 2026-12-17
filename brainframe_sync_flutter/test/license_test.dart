// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('every source file carries the MPL notice', () {
    const notice = 'subject to the terms of the Mozilla Public';
    const extensions = ['.dart', '.kt', '.swift'];
    final offenders = [
      for (final directory in [
        'lib',
        'test',
        'android/src',
        'ios/brainframe_sync_flutter/Sources',
        'example/lib',
        'example/android/app/src',
        'example/ios/Runner',
        'example/ios/RunnerTests',
      ])
        for (final entry in Directory(directory).listSync(recursive: true))
          if (entry is File &&
              extensions.any(entry.path.endsWith) &&
              !entry.readAsStringSync().contains(notice))
            entry.path,
    ];
    expect(offenders, isEmpty);
  });
}
