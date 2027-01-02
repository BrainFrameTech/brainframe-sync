// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:async';
import 'dart:collection';

import 'engram_limits.dart';

/// The memory every connection's incoming records share
/// (records-and-files.md, question 8), and which records are on their way.
///
/// A receiver reserves a record's length before it grants it, and frees it
/// once it has answered, so what is held for records being received, checked
/// or saved never passes [total], and no one peer holds more than [perPeer]:
/// one full-size record. One budget serves every connection.
///
/// The app makes one and gives it to every [RecordSession]; it calls none of
/// its other methods, which the sessions use to share it.
final class RecordBudget {
  /// A budget of [total] bytes, at most [perPeer] of them for one peer.
  RecordBudget({
    this.total = defaultTotal,
    this.perPeer = EngramLimits.mostRecordCap,
    this.files = defaultFiles,
  }) {
    if (perPeer < 1 || perPeer > total) {
      throw ArgumentError.value(perPeer, 'perPeer', 'must be from 1 to total');
    }
  }

  /// 16 MiB: about five full-size records.
  static const defaultTotal = 16 << 20;

  /// The most files arriving at once, across every connection.
  static const defaultFiles = 4;

  /// The most held at once.
  final int total;

  /// The most files arriving at once: each holds one of the app's sinks
  /// open, and up to four sealed pieces, 256 KiB.
  final int files;

  /// The most one peer may hold at once.
  final int perPeer;

  var _used = 0;
  var _highWater = 0;
  final _byPeer = <Object, int>{};
  final _waiting = <void Function()>{};

  /// How many bytes are held now.
  int get used => _used;

  /// The most ever held at once.
  int get highWater => _highWater;

  /// How many bytes [peer] holds now.
  int heldBy(Object peer) => _byPeer[peer] ?? 0;

  /// Whether a record of [bytes] could ever be held: no larger than either
  /// limit.
  bool fits(int bytes) => bytes >= 0 && bytes <= perPeer;

  /// Reserves [bytes] for [peer], if there is room, and says whether there
  /// was.
  bool reserve(Object peer, int bytes) {
    if (!fits(bytes)) {
      throw ArgumentError.value(bytes, 'bytes', 'can never be held');
    }
    final held = heldBy(peer);
    if (_used + bytes > total || held + bytes > perPeer) return false;
    _used += bytes;
    _byPeer[peer] = held + bytes;
    if (_used > _highWater) _highWater = _used;
    return true;
  }

  /// Frees [bytes] that [peer] reserved, and lets those waiting try again.
  void release(Object peer, int bytes) {
    final held = heldBy(peer);
    if (bytes < 0 || bytes > held) {
      throw StateError('$peer frees $bytes bytes but holds $held.');
    }
    _used -= bytes;
    if (held == bytes) {
      _byPeer.remove(peer);
    } else {
      _byPeer[peer] = held - bytes;
    }
    _wake();
  }

  void _wake() {
    final waiting = [..._waiting];
    _waiting.clear();
    for (final retry in waiting) {
      retry();
    }
  }

  final _arriving = <Object>{};

  /// Claims [record], a key naming one record in one engram, for one
  /// connection to receive, and says whether it was free: a record already
  /// on its way from another device isn't wanted again.
  bool claim(Object record) => _arriving.add(record);

  /// Frees [record], once it is answered or its connection closes, and lets
  /// those waiting try again.
  void unclaim(Object record) {
    if (_arriving.remove(record)) _wake();
  }

  /// How many records are claimed.
  int get claimed => _arriving.length;

  final _checking = <Object, Queue<Completer<void>>>{};

  /// Waits until no other connection is checking or saving [record], a key
  /// naming one record in one engram, and then holds it until [checkDone]:
  /// two versions of one edit arriving at once are checked one after the
  /// other, so the second is seen as conflicting. Each connection checks
  /// one record at a time, so at most one waits for each.
  Future<void> checkTurn(Object record) {
    final waiting = _checking[record];
    if (waiting == null) {
      _checking[record] = Queue();
      return Future.value();
    }
    final turn = Completer<void>();
    waiting.add(turn);
    return turn.future;
  }

  /// Lets the next connection waiting check [record].
  void checkDone(Object record) {
    final waiting = _checking[record];
    if (waiting == null) return;
    if (waiting.isEmpty) {
      _checking.remove(record);
    } else {
      waiting.removeFirst().complete();
    }
  }

  /// How many records are being checked or saved.
  int get checking => _checking.length;

  final _filesArriving = <Object, Object>{};

  /// Claims [file], a key naming one file in one engram, for [peer] to
  /// send, and says whether there was room: at most [files] at once, one
  /// from each peer, and none from two.
  bool claimFile(Object peer, Object file) {
    if (_filesArriving.length >= files ||
        _filesArriving.containsKey(peer) ||
        _filesArriving.containsValue(file)) {
      return false;
    }
    _filesArriving[peer] = file;
    return true;
  }

  /// Frees [file], claimed for [peer], once it has arrived or stopped.
  void releaseFile(Object peer, Object file) {
    if (_filesArriving[peer] == file) _filesArriving.remove(peer);
  }

  /// How many files are arriving.
  int get filesArriving => _filesArriving.length;

  /// Calls [retry] once, the next time anything is freed.
  void whenFreed(void Function() retry) => _waiting.add(retry);

  /// Stops [retry] being called.
  void stopWaiting(void Function() retry) => _waiting.remove(retry);
}
