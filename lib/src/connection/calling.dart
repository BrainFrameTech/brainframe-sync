// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

/// What a device remembers about the addresses it calls (docs/design/
/// connection.md, decision 9, "Calling out, in rounds"). Every table is
/// bounded, and forgets its oldest entry first.
library;

import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'connection_key.dart';
import 'ensemble_id.dart';
import 'limits.dart';

/// A member in an ensemble, as a target of calls.
typedef Member = (EnsembleId ensemble, ConnectionKey remote);

/// Members whose knocks failed at an address and port, left out of its next
/// rounds for [ConnectionLimits.missTime]. When one is forgotten, [onExpired]
/// is told where to call again.
final class MissTable {
  /// An empty table.
  MissTable(this._limits, this._onExpired);

  final ConnectionLimits _limits;
  final void Function(InternetAddress address, int port) _onExpired;
  // In the order added, so the first is the oldest.
  final _entries = <(InternetAddress, int, Member), Timer>{};

  /// How many misses are remembered.
  int get length => _entries.length;

  /// Whether [member] is remembered as not at [port] of [address].
  bool contains(InternetAddress address, int port, Member member) =>
      _entries.containsKey((address, port, member));

  /// Remembers [member] as not at [port] of [address], from now.
  void add(InternetAddress address, int port, Member member) {
    final key = (address, port, member);
    _entries.remove(key)?.cancel();
    if (_entries.length >= _limits.membersRemembered) {
      _entries.remove(_entries.keys.first)!.cancel();
    }
    _entries[key] = Timer(_limits.missTime, () {
      _entries.remove(key);
      _onExpired(address, port);
    });
  }

  /// Forgets every miss at [port] of [address], as when another device is
  /// announced there.
  void forgetAt(InternetAddress address, int port) {
    final gone = [
      for (final key in _entries.keys)
        if (key.$1 == address && key.$2 == port) key,
    ];
    for (final key in gone) {
      _entries.remove(key)!.cancel();
    }
  }

  /// Forgets everything.
  void clear() {
    for (final timer in _entries.values) {
      timer.cancel();
    }
    _entries.clear();
  }
}

/// Members not called for a while, since they lost their place or were
/// refused one. When the time is up, [onDue] is told the address to call.
final class HoldTable {
  /// An empty table.
  HoldTable(this._limits, this._onDue);

  final ConnectionLimits _limits;
  final void Function(InternetAddress address) _onDue;
  final _entries = <Member, Timer>{};

  /// How many members are held back.
  int get length => _entries.length;

  /// Whether [member] is held back.
  bool contains(Member member) => _entries.containsKey(member);

  /// Holds [member] back for [delay], then calls [address] again for it.
  void add(Member member, InternetAddress address, Duration delay) {
    _entries.remove(member)?.cancel();
    if (_entries.length >= _limits.membersRemembered) {
      _entries.remove(_entries.keys.first)!.cancel();
    }
    _entries[member] = Timer(delay, () {
      _entries.remove(member);
      _onDue(address);
    });
  }

  /// Lets every member of [ensemble] be called again at once.
  void release(EnsembleId ensemble) {
    final gone = [
      for (final member in _entries.keys)
        if (member.$1 == ensemble) member,
    ];
    for (final member in gone) {
      _entries.remove(member)!.cancel();
    }
  }

  /// Forgets everything.
  void clear() {
    for (final timer in _entries.values) {
      timer.cancel();
    }
    _entries.clear();
  }
}

/// When each address may be called again.
///
/// A round to an address starts at most once in [ConnectionLimits.firstWait],
/// counted from the last one, whatever starts it. After a round where nothing
/// answered, there is also a wait that doubles each time, to
/// [ConnectionLimits.longestWait]. A round asked for too soon is started by
/// [onOpen] once both are over.
final class WaitTable {
  /// An empty table.
  WaitTable(this._limits, this._onOpen);

  final ConnectionLimits _limits;
  final void Function(InternetAddress address, Set<int> ports) _onOpen;
  final _entries = <InternetAddress, _Wait>{};

  /// How many addresses have a wait.
  int get length => _entries.length;

  /// Whether a round may start at [address] now.
  bool mayStart(InternetAddress address) =>
      !(_entries[address]?.isActive ?? false);

  /// Asks for a round to [port] of [address] once the wait is over.
  void ask(InternetAddress address, int port) =>
      _entry(address).asked.add(port);

  /// A round to [address] is starting, so no other may for a while.
  void started(InternetAddress address) {
    final wait = _entry(address);
    wait.gap?.cancel();
    wait.gap = Timer(_limits.firstWait, () => _open(address));
  }

  /// A round to [address] connected nothing, so the wait grows.
  void failed(InternetAddress address) {
    final wait = _entry(address);
    wait.failures++;
    var delay = _limits.firstWait;
    for (var i = 1; i < wait.failures && delay < _limits.longestWait; i++) {
      delay *= 2;
    }
    if (delay > _limits.longestWait) delay = _limits.longestWait;
    wait.backoff?.cancel();
    wait.backoff = Timer(delay, () => _open(address));
  }

  /// The right device is at [address], or another was announced there, so
  /// the wait goes. The gap since the last round stays.
  void reset(InternetAddress address) {
    final wait = _entries[address];
    if (wait == null) return;
    wait.failures = 0;
    wait.backoff?.cancel();
    wait.backoff = null;
    _open(address);
  }

  /// Forgets everything.
  void clear() {
    for (final wait in _entries.values) {
      wait.cancel();
    }
    _entries.clear();
  }

  _Wait _entry(InternetAddress address) {
    final known = _entries[address];
    if (known != null) return known;
    if (_entries.length >= _limits.addressesRemembered) {
      _entries.remove(_entries.keys.first)!.cancel();
    }
    return _entries[address] = _Wait();
  }

  void _open(InternetAddress address) {
    final wait = _entries[address];
    if (wait == null || wait.isActive) return;
    final asked = {...wait.asked};
    wait.asked.clear();
    if (wait.failures == 0) _entries.remove(address);
    if (asked.isNotEmpty) _onOpen(address, asked);
  }
}

final class _Wait {
  Timer? gap;
  Timer? backoff;
  var failures = 0;
  final asked = <int>{};

  bool get isActive => (gap?.isActive ?? false) || (backoff?.isActive ?? false);

  void cancel() {
    gap?.cancel();
    backoff?.cancel();
  }
}

/// Failed knocks this device has made at each address, each counted over a
/// window from the first. When a window ends, [onRefilled] is told.
final class KnockBudget {
  /// An empty budget.
  KnockBudget(this._limits, this._onRefilled);

  final ConnectionLimits _limits;
  final void Function(InternetAddress address) _onRefilled;
  final _counts = <InternetAddress, ({int count, Timer window})>{};

  /// Whether the knocks at [address] are spent until the window ends.
  bool isSpent(InternetAddress address) =>
      (_counts[address]?.count ?? 0) >= _limits.failedKnocks;

  /// Counts a failed knock at [address].
  void add(InternetAddress address) {
    final known = _counts[address];
    if (known != null) {
      _counts[address] = (count: known.count + 1, window: known.window);
      return;
    }
    if (_counts.length >= _limits.addressesRemembered) {
      _counts.remove(_counts.keys.first)!.window.cancel();
    }
    _counts[address] = (
      count: 1,
      window: Timer(_limits.failureWindow, () {
        _counts.remove(address);
        _onRefilled(address);
      }),
    );
  }

  /// Forgets everything.
  void clear() {
    for (final entry in _counts.values) {
      entry.window.cancel();
    }
    _counts.clear();
  }
}

/// A fixed number of turns, taken in the order asked.
final class Slots {
  /// [count] turns.
  Slots(this._free);

  int _free;
  final _waiting = Queue<Completer<void>>();

  /// How many turns are taken.
  int taken(int count) => count - _free;

  /// Waits for a turn.
  Future<void> take() {
    if (_free > 0) {
      _free--;
      return Future.value();
    }
    final turn = Completer<void>();
    _waiting.add(turn);
    return turn.future;
  }

  /// Gives a turn back, to whoever waits longest.
  void give() {
    if (_waiting.isNotEmpty) {
      _waiting.removeFirst().complete();
    } else {
      _free++;
    }
  }

  /// Lets everyone waiting go at once, as on shutting down.
  void releaseAll() {
    while (_waiting.isNotEmpty) {
      _waiting.removeFirst().complete();
    }
  }
}
