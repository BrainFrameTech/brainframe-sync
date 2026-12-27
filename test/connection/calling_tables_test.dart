// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

@Timeout(Duration(seconds: 30))
library;

import 'dart:io';

import 'package:brainframe_sync/src/connection/calling.dart';
import 'package:brainframe_sync/src/connection/connection_key.dart';
import 'package:brainframe_sync/src/connection/ensemble_id.dart';
import 'package:brainframe_sync/src/connection/limits.dart';
import 'package:fake_async/fake_async.dart';
import 'package:test/test.dart';

void main() {
  const limits = ConnectionLimits(membersRemembered: 3, addressesRemembered: 3);
  final ensemble = EnsembleId(const [1]);
  Member member(int i) => (ensemble, ConnectionKey(List.filled(32, i)));
  InternetAddress address(int i) => InternetAddress('10.0.0.$i');

  test('members held back stop at the limit, the oldest let go first', () {
    fakeAsync((async) {
      final due = <InternetAddress>[];
      final holds = HoldTable(limits, due.add);
      for (var i = 0; i < 5; i++) {
        holds.add(member(i), address(i), const Duration(minutes: 5));
      }
      expect(holds.length, 3);
      expect(holds.contains(member(0)), isFalse);
      expect(holds.contains(member(4)), isTrue);
      async.elapse(const Duration(minutes: 5));
      expect(due, [address(2), address(3), address(4)]);
      expect(holds.length, 0);
    });
  });

  test('waits stop at the limit, the oldest dropped first', () {
    fakeAsync((async) {
      final opened = <InternetAddress>[];
      final waits = WaitTable(limits, (a, _) => opened.add(a));
      for (var i = 0; i < 5; i++) {
        waits
          ..started(address(i))
          ..failed(address(i));
      }
      expect(waits.length, 3);
      expect(waits.mayStart(address(0)), isTrue);
      expect(waits.mayStart(address(4)), isFalse);
      waits.clear();
      expect(async.pendingTimers, isEmpty);
    });
  });

  test('the knock budget stops at the limit, the oldest dropped first', () {
    fakeAsync((async) {
      final refilled = <InternetAddress>[];
      final budget = KnockBudget(
        const ConnectionLimits(failedKnocks: 1, addressesRemembered: 3),
        refilled.add,
      );
      for (var i = 0; i < 5; i++) {
        budget.add(address(i));
      }
      expect(budget.isSpent(address(0)), isFalse);
      expect(budget.isSpent(address(4)), isTrue);
      async.elapse(const Duration(minutes: 1));
      expect(refilled, [address(2), address(3), address(4)]);
      expect(budget.isSpent(address(4)), isFalse);
    });
  });

  test('misses are forgotten at one address and port only', () {
    fakeAsync((async) {
      final misses = MissTable(limits, (_, _) {});
      misses
        ..add(address(1), 1, member(1))
        ..add(address(1), 2, member(1))
        ..forgetAt(address(1), 1);
      expect(misses.contains(address(1), 1, member(1)), isFalse);
      expect(misses.contains(address(1), 2, member(1)), isTrue);
      misses.clear();
      expect(async.pendingTimers, isEmpty);
    });
  });

  test('turns are given in the order asked, and all at once on closing', () {
    fakeAsync((async) {
      final slots = Slots(1);
      final order = <int>[];
      slots.take().then((_) => order.add(0));
      slots.take().then((_) => order.add(1));
      slots.take().then((_) => order.add(2));
      async.flushMicrotasks();
      expect(order, [0]);
      expect(slots.taken(1), 1);
      slots.give();
      async.flushMicrotasks();
      expect(order, [0, 1]);
      slots.releaseAll();
      async.flushMicrotasks();
      expect(order, [0, 1, 2]);
    });
  });
}
