// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:convert';
import 'dart:typed_data';

// The small part of DNS that discovery needs (RFC 1035, 2782 and 6762). The
// parser reads bytes from strangers, so every length is checked before use and
// every failure is a FormatException.

/// The DNS record types discovery uses.
///
/// DNS is the system that turns names like `example.com` into addresses. Its
/// answers are *records*, and each record has a type saying what it holds. mDNS
/// uses the same records on a local network, with no server: every device
/// answers for itself.
///
/// The numbers are fixed by the DNS standards, so they can't be changed here.
/// RFC 1035 defines them all except [srv], which is in RFC 2782. The full list
/// is kept by IANA: https://www.iana.org/assignments/dns-parameters
///
/// A device announces itself with one record of each type, read as a chain:
///
/// 1. [ptr]: "there is a BrainFrame service, and its name is X"
/// 2. [srv]: "X is on host H, at port 43501"
/// 3. [txt]: "X uses version 0 of the announcement format"
/// 4. [a]: "host H has the address 192.168.1.20"
abstract final class DnsType {
  /// Address: the IPv4 address of a host.
  static const a = 1;

  /// Pointer: a name that leads to another name. Asking for the pointers of a
  /// service type lists every device that offers the service.
  static const ptr = 12;

  /// Text: short strings with extra details, usually `key=value`.
  static const txt = 16;

  /// Service: the host and port where a service can be reached.
  static const srv = 33;

  /// Not a record type. A question uses it to ask for every type at once.
  static const any = 255;
}

/// A question in a query.
///
/// Names are lowercase, with labels joined by dots. A dot inside a label is
/// written `\.` so it can't pass for a separator.
typedef DnsQuestion = ({String name, int type});

/// A resource record.
final class DnsRecord {
  /// Creates a record that lives for [ttl] seconds.
  const DnsRecord(this.name, this.ttl, this.data);

  /// What the record describes.
  final String name;

  /// How many seconds it stays valid. Zero means goodbye.
  final int ttl;

  /// The content.
  final DnsData data;
}

/// The content of a record.
sealed class DnsData {
  const DnsData();
}

/// A pointer to [target].
final class PtrData extends DnsData {
  /// Creates a pointer.
  const PtrData(this.target);

  /// The name pointed to.
  final String target;
}

/// A service at [port] on the host [target].
final class SrvData extends DnsData {
  /// Creates a service location.
  const SrvData(this.port, this.target);

  /// The service's port.
  final int port;

  /// The host's name.
  final String target;
}

/// A list of strings, usually `key=value`.
final class TxtData extends DnsData {
  /// Creates a text record.
  const TxtData(this.strings);

  /// The strings. Bytes outside ASCII are kept one character per byte.
  final List<String> strings;
}

/// An IPv4 address.
final class AddressData extends DnsData {
  /// Creates an address from its 4 [bytes].
  const AddressData(this.bytes);

  /// The address.
  final Uint8List bytes;
}

/// A DNS message: a query or a response.
final class DnsMessage {
  /// Creates a query.
  const DnsMessage.query(this.questions)
    : isResponse = false,
      records = const [];

  /// Creates a response.
  const DnsMessage.response(this.records)
    : isResponse = true,
      questions = const [];

  const DnsMessage._(this.isResponse, this.questions, this.records);

  /// Reads a message.
  ///
  /// Records of types this package doesn't use are skipped, and so is
  /// everything after the first [maxEntries] questions and records. Throws a
  /// [FormatException] if the bytes are malformed.
  factory DnsMessage.parse(Uint8List bytes) {
    if (bytes.length > maxBytes) throw const FormatException('Too long');
    final reader = _Reader(bytes)..skip(2);
    final flags = reader.uint16();
    if (flags & _opcodeAndRcode != 0) {
      throw const FormatException('Not a standard query or response');
    }
    final questionCount = reader.uint16();
    final recordCount = reader.uint16() + reader.uint16() + reader.uint16();

    var budget = maxEntries;
    final questions = <DnsQuestion>[];
    for (var i = 0; i < questionCount; i++) {
      // Records can't be found without reading every question before them.
      if (budget-- == 0) return DnsMessage._(false, questions, const []);
      final name = reader.name();
      final type = reader.uint16();
      if (reader.uint16() & _classMask == _internet) {
        questions.add((name: name, type: type));
      }
    }
    final records = <DnsRecord>[];
    for (var i = 0; i < recordCount && budget-- > 0; i++) {
      final record = reader.record();
      if (record != null) records.add(record);
    }
    return DnsMessage._(flags & _responseFlag != 0, questions, records);
  }

  /// The largest packet mDNS allows.
  static const maxBytes = 9000;

  /// The most questions and records read from one message.
  static const maxEntries = 64;

  static const _responseFlag = 0x8000;
  static const _authoritativeFlag = 0x0400;
  static const _opcodeAndRcode = 0x780F;
  static const _internet = 1;
  static const _classMask = 0x7FFF;
  static const _cacheFlush = 0x8000;

  /// Whether this is a response rather than a query.
  final bool isResponse;

  /// What a query asks.
  final List<DnsQuestion> questions;

  /// Every record, from all sections.
  final List<DnsRecord> records;

  /// Writes the message.
  Uint8List toBytes() {
    final writer = _Writer()
      ..uint16(0)
      ..uint16(isResponse ? _responseFlag | _authoritativeFlag : 0)
      ..uint16(questions.length)
      ..uint16(records.length)
      ..uint16(0)
      ..uint16(0);
    for (final question in questions) {
      writer
        ..name(question.name)
        ..uint16(question.type)
        ..uint16(_internet);
    }
    records.forEach(writer.record);
    return writer.bytes.takeBytes();
  }
}

final class _Reader {
  _Reader(this._bytes);

  static const _maxNameLength = 255;

  final Uint8List _bytes;
  int _at = 0;

  void skip(int count) {
    if (count > _bytes.length - _at) throw const FormatException('Cut short');
    _at += count;
  }

  int uint8() {
    skip(1);
    return _bytes[_at - 1];
  }

  int uint16() => uint8() << 8 | uint8();

  Uint8List take(int count) {
    skip(count);
    return Uint8List.sublistView(_bytes, _at - count, _at);
  }

  String name() {
    final labels = <String>[];
    var length = 1;
    var segmentStart = _at;
    int? resumeAt;
    while (true) {
      final size = uint8();
      if (size == 0) break;
      if (size >= 0xC0) {
        // The rest of the name is elsewhere. Only ever going backwards means
        // this has to end.
        final target = (size & 0x3F) << 8 | uint8();
        if (target >= segmentStart) {
          throw const FormatException('Name does not point backwards');
        }
        resumeAt ??= _at;
        _at = segmentStart = target;
        continue;
      }
      if (size > 63) throw const FormatException('Unknown label type');
      length += size + 1;
      if (length > _maxNameLength) throw const FormatException('Name too long');
      labels.add(latin1.decode(take(size)).replaceAll('.', r'\.'));
    }
    if (resumeAt != null) _at = resumeAt;
    return labels.join('.').toLowerCase();
  }

  /// Reads a record, or returns null if it is of a type not used here.
  DnsRecord? record() {
    final owner = name();
    final type = uint16();
    final isInternet = uint16() & DnsMessage._classMask == DnsMessage._internet;
    final ttl = uint16() << 16 | uint16();
    final size = uint16();
    final end = _at + size;
    if (end > _bytes.length) throw const FormatException('Cut short');

    final data = !isInternet
        ? null
        : switch (type) {
            DnsType.ptr => PtrData(name()),
            DnsType.srv => _srv(),
            DnsType.txt => _txt(end),
            DnsType.a => AddressData(take(4)),
            _ => null,
          };
    if (data == null) {
      _at = end;
      return null;
    }
    if (_at != end) throw const FormatException('Wrong record length');
    return DnsRecord(owner, ttl, data);
  }

  SrvData _srv() {
    skip(4); // Priority and weight.
    return SrvData(uint16(), name());
  }

  TxtData _txt(int end) {
    final strings = <String>[];
    while (_at < end) {
      strings.add(latin1.decode(take(uint8())));
    }
    return TxtData(strings);
  }
}

final class _Writer {
  final bytes = BytesBuilder(copy: false);

  void uint16(int value) => bytes
    ..addByte(value >> 8 & 0xFF)
    ..addByte(value & 0xFF);

  void string(String value) => bytes
    ..addByte(value.length)
    ..add(latin1.encode(value));

  // Only writes this package's own names, which have no dots inside labels.
  void name(String value) {
    value.split('.').forEach(string);
    bytes.addByte(0);
  }

  void record(DnsRecord record) {
    final content = _Writer();
    final int type;
    switch (record.data) {
      case PtrData(:final target):
        type = DnsType.ptr;
        content.name(target);
      case SrvData(:final port, :final target):
        type = DnsType.srv;
        content
          ..uint16(0)
          ..uint16(0)
          ..uint16(port)
          ..name(target);
      case TxtData(:final strings):
        type = DnsType.txt;
        strings.forEach(content.string);
      case AddressData(bytes: final address):
        type = DnsType.a;
        content.bytes.add(address);
    }
    // Many devices share a PTR record; the others belong to one device.
    final isShared = type == DnsType.ptr;
    final contentBytes = content.bytes.takeBytes();
    name(record.name);
    uint16(type);
    uint16(DnsMessage._internet | (isShared ? 0 : DnsMessage._cacheFlush));
    uint16(record.ttl >> 16);
    uint16(record.ttl);
    uint16(contentBytes.length);
    bytes.add(contentBytes);
  }
}
