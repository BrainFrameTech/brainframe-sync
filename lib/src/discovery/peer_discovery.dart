// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:io';

/// Finds addresses on the local network that might have a peer.
///
/// Everything it reports is an unproven hint: anyone on the network can send a
/// false announcement. Identity is proved only by connecting.
abstract interface class PeerDiscovery {
  /// Candidates appearing and disappearing.
  ///
  /// A broadcast stream, so listen before calling [start] to miss nothing.
  ///
  /// On some platforms it can also carry errors, such as
  /// [LocalNetworkAccessDenied] when the user refuses access while discovery
  /// is running. Discovery keeps running after an error.
  Stream<DiscoveryEvent> get events;

  /// Announces [port] under a new random name and starts listening.
  ///
  /// Throws a [StateError] if discovery is already running.
  Future<void> start({required int port});

  /// Says goodbye, reports every candidate as lost, and stops listening.
  ///
  /// Does nothing if discovery is not running.
  Future<void> stop();
}

/// A change in which candidates can be seen.
sealed class DiscoveryEvent {
  const DiscoveryEvent(this.candidate);

  /// The candidate that changed.
  final Candidate candidate;
}

/// A candidate appeared.
final class CandidateFound extends DiscoveryEvent {
  /// Creates the event for [candidate].
  const CandidateFound(super.candidate);
}

/// A candidate said goodbye or stopped announcing itself.
///
/// Goodbyes can be forged, so this is no reason to close a connection.
final class CandidateLost extends DiscoveryEvent {
  /// Creates the event for [candidate].
  const CandidateLost(super.candidate);
}

/// A place a peer might be listening.
final class Candidate {
  /// Creates a candidate.
  const Candidate({
    required this.name,
    required this.address,
    required this.port,
  });

  /// The random name it announced. Not an identity: it changes often, and
  /// anyone can copy it. One device on two networks has the same name twice.
  final String name;

  /// Where the announcement came from.
  final InternetAddress address;

  /// The port it announced.
  final int port;

  @override
  bool operator ==(Object other) =>
      other is Candidate &&
      other.name == name &&
      other.address == address &&
      other.port == port;

  @override
  int get hashCode => Object.hash(name, address, port);

  @override
  String toString() => '${address.address}:$port ($name)';
}

/// The operating system refused access to the local network, usually because
/// the user declined the permission prompt.
final class LocalNetworkAccessDenied implements Exception {
  /// Creates the exception.
  const LocalNetworkAccessDenied();

  @override
  String toString() =>
      'LocalNetworkAccessDenied: access to the local network was refused';
}

/// Throws unless [port] is one a peer can listen on.
void checkPort(int port) => RangeError.checkValueInInterval(port, 1, 65535);
