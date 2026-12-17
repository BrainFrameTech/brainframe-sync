// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:async';
import 'dart:io';

import 'peer_discovery.dart';

/// The candidates currently visible, with limits on what strangers can add.
///
/// The limits are estimates, not measurements. They are private to this device,
/// so they can change without affecting other peers. They are low because each
/// candidate is an address the app may spend time trying to connect to.
final class CandidateTable {
  /// Creates an empty table that reports its changes to [onEvent].
  CandidateTable(this.onEvent);

  /// The most candidates kept from one address.
  ///
  /// A device normally has one. The rest allows for several copies running on
  /// one machine, and for old names left behind by a crash.
  static const maxPerAddress = 8;

  /// The most candidates kept in total.
  ///
  /// Far more than a home needs. A higher limit would not stop an attacker, who
  /// can fill a large table almost as easily as a small one.
  static const maxTotal = 64;

  /// The longest a candidate is kept without a new announcement.
  static const maxLifetime = Duration(seconds: 120);

  /// Receives each change.
  final void Function(DiscoveryEvent event) onEvent;

  // Keyed by address as well as name, so copying a peer's name from another
  // address can neither replace nor remove the real one.
  final _entries = <(InternetAddress, String), _Entry>{};

  /// How many candidates are held.
  int get length => _entries.length;

  /// Adds [candidate], or keeps it for longer if it is already here.
  ///
  /// It is kept for [lifetime], at most [maxLifetime]. A null lifetime keeps
  /// it until [goodbye] or [forget], for platforms that report removals
  /// themselves.
  void announce(Candidate candidate, Duration? lifetime) {
    final key = (candidate.address, candidate.name);
    final known = _entries[key];
    if (known != null && known.candidate == candidate) {
      known.expiry?.cancel();
      known.expiry = _expireAfter(key, lifetime);
      return;
    }
    if (known != null) {
      _remove(key); // Same name and address on a new port.
    } else if (_isFull(candidate.address)) {
      return;
    }
    _entries[key] = _Entry(candidate, _expireAfter(key, lifetime));
    onEvent(CandidateFound(candidate));
  }

  /// Removes the candidate called [name] at [address], if there is one.
  void goodbye(InternetAddress address, String name) =>
      _remove((address, name));

  /// Removes every candidate called [name], at any address.
  void forget(String name) =>
      _entries.keys.where((key) => key.$2 == name).toList().forEach(_remove);

  /// Removes every candidate.
  void clear() => _entries.keys.toList().forEach(_remove);

  bool _isFull(InternetAddress address) =>
      _entries.length >= maxTotal ||
      _entries.keys.where((key) => key.$1 == address).length >= maxPerAddress;

  Timer? _expireAfter((InternetAddress, String) key, Duration? lifetime) =>
      lifetime == null
      ? null
      : Timer(
          lifetime < maxLifetime ? lifetime : maxLifetime,
          () => _remove(key),
        );

  void _remove((InternetAddress, String) key) {
    final entry = _entries.remove(key);
    if (entry == null) return;
    entry.expiry?.cancel();
    onEvent(CandidateLost(entry.candidate));
  }
}

final class _Entry {
  _Entry(this.candidate, this.expiry);

  final Candidate candidate;
  Timer? expiry;
}
