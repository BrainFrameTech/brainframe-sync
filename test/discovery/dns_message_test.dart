// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:math';
import 'dart:typed_data';

import 'package:brainframe_sync/src/discovery/dns_message.dart';
import 'package:test/test.dart';

void main() {
  /// A message header followed by [body].
  Uint8List message(
    List<int> body, {
    int flags = 0x84,
    int questions = 0,
    int answers = 0,
  }) => Uint8List.fromList([
    ...[0, 0, flags, 0],
    ...[questions >> 8, questions & 0xFF, answers >> 8, answers & 0xFF],
    ...[0, 0, 0, 0],
    ...body,
  ]);

  Matcher isMalformed() => throwsA(isA<FormatException>());

  test('a query survives a round trip', () {
    const query = DnsMessage.query([(name: 'a.local', type: DnsType.ptr)]);
    final parsed = DnsMessage.parse(query.toBytes());
    expect(parsed.isResponse, isFalse);
    expect(parsed.questions, [(name: 'a.local', type: DnsType.ptr)]);
    expect(parsed.records, isEmpty);
  });

  test('every record type survives a round trip', () {
    final response = DnsMessage.response([
      const DnsRecord('s.local', 120, PtrData('x.s.local')),
      const DnsRecord('x.s.local', 70000, SrvData(4242, 'h.local')),
      const DnsRecord('x.s.local', 0, TxtData(['v=0', ''])),
      DnsRecord('h.local', 1, AddressData(Uint8List.fromList([10, 0, 0, 1]))),
    ]);
    final records = DnsMessage.parse(response.toBytes()).records;

    expect(records.map((r) => r.ttl), [120, 70000, 0, 1]);
    expect((records[0].data as PtrData).target, 'x.s.local');
    expect((records[1].data as SrvData).port, 4242);
    expect((records[1].data as SrvData).target, 'h.local');
    expect((records[2].data as TxtData).strings, ['v=0', '']);
    expect((records[3].data as AddressData).bytes, [10, 0, 0, 1]);
  });

  test('names are lowercased and follow pointers backwards', () {
    final parsed = DnsMessage.parse(
      message(questions: 2, flags: 0, [
        ...[1, 0x41, 0, 0, 12, 0, 1], // "A", at offset 12.
        ...[1, 0x42, 0xC0, 12, 0, 12, 0, 1], // "B", then offset 12.
      ]),
    );
    expect(parsed.questions.map((q) => q.name), ['a', 'b.a']);
  });

  test('a dot inside a label cannot pass for a separator', () {
    final parsed = DnsMessage.parse(
      message(questions: 1, flags: 0, [3, 0x61, 0x2E, 0x62, 0, 0, 12, 0, 1]),
    );
    expect(parsed.questions.single.name, r'a\.b');
  });

  test('unused types and classes are skipped', () {
    final parsed = DnsMessage.parse(
      message(answers: 3, [
        ...[0, 0, 47, 0, 1, 0, 0, 0, 1, 0, 2, 9, 9], // NSEC
        ...[0, 0, 1, 0, 3, 0, 0, 0, 1, 0, 4, 1, 2, 3, 4], // Not internet.
        ...[0, 0, 1, 0, 1, 0, 0, 0, 1, 0, 4, 1, 2, 3, 4],
      ]),
    );
    expect(parsed.records.single.data, isA<AddressData>());
  });

  group('malformed:', () {
    test('a name that points at itself', () {
      final bytes = message(questions: 1, [0xC0, 12, 0, 12, 0, 1]);
      expect(() => DnsMessage.parse(bytes), isMalformed());
    });

    test('two names that point at each other', () {
      final bytes = message(questions: 1, [0xC0, 14, 0xC0, 12, 0, 12, 0, 1]);
      expect(() => DnsMessage.parse(bytes), isMalformed());
    });

    test('a name that points back into its own labels', () {
      final bytes = message(questions: 1, [1, 0x61, 0xC0, 12, 0, 12, 0, 1]);
      expect(() => DnsMessage.parse(bytes), isMalformed());
    });

    test('a name over 255 bytes', () {
      final label = [63, ...List.filled(63, 0x61)];
      final bytes = message(questions: 1, [
        for (var i = 0; i < 4; i++) ...label,
        ...[0, 0, 12, 0, 1],
      ]);
      expect(() => DnsMessage.parse(bytes), isMalformed());
    });

    test('an unknown label type', () {
      final bytes = message(questions: 1, [0x40, 0, 0, 12, 0, 1]);
      expect(() => DnsMessage.parse(bytes), isMalformed());
    });

    test('a record longer than the packet', () {
      final bytes = message(answers: 1, [
        ...[0, 0, 47, 0, 1, 0, 0, 0, 1, 0xFF, 0xFF],
      ]);
      expect(() => DnsMessage.parse(bytes), isMalformed());
    });

    test('a record whose content overruns its length', () {
      final bytes = message(answers: 1, [
        ...[0, 0, 16, 0, 1, 0, 0, 0, 1, 0, 2, 5, 1, 1, 1, 1, 1],
      ]);
      expect(() => DnsMessage.parse(bytes), isMalformed());
    });

    test('an unusual opcode', () {
      expect(() => DnsMessage.parse(message([], flags: 0x08)), isMalformed());
    });

    test('a packet over the mDNS maximum', () {
      final bytes = message(List.filled(DnsMessage.maxBytes, 0));
      expect(() => DnsMessage.parse(bytes), isMalformed());
    });

    test('every way of cutting a real message short', () {
      final bytes = DnsMessage.response([
        const DnsRecord('s.local', 120, PtrData('x.s.local')),
        const DnsRecord('x.s.local', 120, SrvData(4242, 'h.local')),
        const DnsRecord('x.s.local', 120, TxtData(['v=0'])),
      ]).toBytes();
      for (var end = 0; end < bytes.length; end++) {
        final cut = Uint8List.sublistView(bytes, 0, end);
        expect(() => DnsMessage.parse(cut), isMalformed(), reason: '$end');
      }
    });
  });

  test('reading stops at the entry limit', () {
    const question = [0, 0, 12, 0, 1];
    const record = [0, 0, 1, 0, 1, 0, 0, 0, 1, 0, 4, 1, 2, 3, 4];
    final questions = DnsMessage.parse(
      message(questions: 500, [for (var i = 0; i < 500; i++) ...question]),
    );
    final records = DnsMessage.parse(
      message(answers: 500, [for (var i = 0; i < 500; i++) ...record]),
    );
    expect(questions.questions, hasLength(DnsMessage.maxEntries));
    expect(records.records, hasLength(DnsMessage.maxEntries));
  });

  test(
    'random and damaged bytes only ever cause a FormatException',
    () {
      final random = Random(1);
      final real = DnsMessage.response([
        const DnsRecord('s.local', 120, PtrData('x.s.local')),
        const DnsRecord('x.s.local', 120, SrvData(4242, 'h.local')),
        const DnsRecord('x.s.local', 120, TxtData(['v=0'])),
      ]).toBytes();
      for (var i = 0; i < 20000; i++) {
        final Uint8List bytes;
        if (i.isEven) {
          bytes = Uint8List.fromList(real);
          for (var j = 0; j < 3; j++) {
            bytes[random.nextInt(bytes.length)] = random.nextInt(256);
          }
        } else {
          bytes = Uint8List.fromList([
            for (var j = random.nextInt(80); j > 0; j--) random.nextInt(256),
          ]);
        }
        try {
          DnsMessage.parse(bytes);
        } on FormatException {
          // Expected for most of them.
        }
      }
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );
}
