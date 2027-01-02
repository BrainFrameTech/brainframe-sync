// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

// Stops a test left waiting. One spinning inside fakeAsync never yields to
// be stopped, so such a test is better kept short.
@Timeout(Duration(minutes: 1))
library;

import 'dart:io';

import 'package:brainframe_sync/brainframe_sync.dart';
import 'package:fake_async/fake_async.dart';
import 'package:test/test.dart';

void main() {
  late List<String> log;
  late CandidateTable table;

  setUp(() {
    log = [];
    table = CandidateTable(
      (event) => log.add(
        '${event is CandidateFound ? '+' : '-'}${event.candidate.name}'
        ':${event.candidate.port}',
      ),
    );
  });

  InternetAddress host(int number) => InternetAddress('10.0.0.$number');

  void announce(String name, {int from = 1, int port = 1, int seconds = 120}) =>
      table.announce(
        Candidate(name: name, address: host(from), port: port),
        Duration(seconds: seconds),
      );

  test('a candidate is reported once, and lost when it goes quiet', () {
    fakeAsync((async) {
      announce('a');
      async.elapse(const Duration(seconds: 100));
      announce('a');
      async.elapse(const Duration(seconds: 119));
      expect(log, ['+a:1']);
      async.elapse(const Duration(seconds: 1));
      expect(log, ['+a:1', '-a:1']);
    });
  });

  test('a claimed lifetime is capped', () {
    fakeAsync((async) {
      announce('a', seconds: 0xFFFFFFFF);
      async.elapse(CandidateTable.maxLifetime);
      expect(table.length, 0);
    });
  });

  test('a changed port replaces the candidate', () {
    announce('a');
    announce('a', port: 2);
    expect(log, ['+a:1', '-a:1', '+a:2']);
    table.clear();
  });

  test('another address can neither remove nor replace a candidate', () {
    announce('a');
    table.goodbye(host(2), 'a');
    expect(log, ['+a:1']);
    announce('a', from: 2, port: 9);
    expect(log, ['+a:1', '+a:9']);
    table.goodbye(host(1), 'a');
    expect(log.last, '-a:1');
    table.clear();
  });

  test('one address cannot fill the table', () {
    for (var i = 0; i < 100; i++) {
      announce('fake$i', from: 66);
    }
    expect(table.length, CandidateTable.maxPerAddress);
    announce('real');
    expect(log.last, '+real:1');
    table.clear();
  });

  test('the table has a total limit, and known candidates stay', () {
    announce('real');
    for (var i = 0; i < 200; i++) {
      announce('fake$i', from: 2 + i);
    }
    expect(table.length, CandidateTable.maxTotal);
    expect(log, isNot(contains('-real:1')));
    table.clear();
    expect(table.length, 0);
  });

  test('without a lifetime, a candidate stays until it is forgotten', () {
    fakeAsync((async) {
      table.announce(Candidate(name: 'a', address: host(1), port: 1), null);
      table.announce(Candidate(name: 'a', address: host(2), port: 1), null);
      async.elapse(const Duration(days: 1));
      expect(table.length, 2);
      table.forget('a');
      expect(log, ['+a:1', '+a:1', '-a:1', '-a:1']);
    });
  });

  test('the exception explains itself', () {
    expect('${const LocalNetworkAccessDenied()}', contains('local network'));
  });
}
