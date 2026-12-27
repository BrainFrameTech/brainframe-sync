// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

/// The limits on calls from other devices (docs/design/connection.md,
/// decision 9).
///
/// They are private to each device, so the defaults can change freely. They
/// exist for tests, and for a device that needs to be stricter. Each default
/// is a named constant, as decision 9's table gives it.
final class ConnectionLimits {
  /// The defaults, unless given.
  const ConnectionLimits({
    this.unprovedCalls = defaultUnprovedCalls,
    this.unprovedFromOneAddress = defaultUnprovedFromOneAddress,
    this.handshakeTime = defaultHandshakeTime,
    this.failedCalls = defaultFailedCalls,
    this.failureWindow = defaultFailureWindow,
    this.addressesRemembered = defaultAddressesRemembered,
    this.places = defaultPlaces,
    this.pingInterval = defaultPingInterval,
    this.silence = defaultSilence,
    this.idleTime = defaultIdleTime,
  });

  /// The default for [unprovedCalls].
  static const defaultUnprovedCalls = 16;

  /// The default for [unprovedFromOneAddress].
  static const defaultUnprovedFromOneAddress = 4;

  /// The default for [handshakeTime], also the default deadline for a call.
  static const defaultHandshakeTime = Duration(seconds: 10);

  /// The default for [failedCalls].
  static const defaultFailedCalls = 30;

  /// The default for [failureWindow].
  static const defaultFailureWindow = Duration(minutes: 1);

  /// The default for [addressesRemembered].
  static const defaultAddressesRemembered = 256;

  /// The default for [places].
  static const defaultPlaces = 32;

  /// The default for [pingInterval].
  static const defaultPingInterval = Duration(seconds: 30);

  /// The default for [silence].
  static const defaultSilence = Duration(seconds: 90);

  /// The default for [idleTime].
  static const defaultIdleTime = Duration(minutes: 5);

  /// Calls being answered whose callers have not yet proved themselves.
  final int unprovedCalls;

  /// How many of those may come from one address.
  final int unprovedFromOneAddress;

  /// How long a caller has to prove itself, from when it gets a place.
  final Duration handshakeTime;

  /// Failed calls from one address in a [failureWindow], after which its
  /// calls are refused unread until the window ends.
  final int failedCalls;

  /// The time that [failedCalls] counts over, from the first failure.
  final Duration failureWindow;

  /// The most addresses a table kept for each address holds. The oldest is
  /// forgotten first.
  final int addressesRemembered;

  /// Places for connections whose other end is proved, in both directions and
  /// in all ensembles, ready or not. A place is for one peer in one ensemble,
  /// and its connections share it while a duplicate is settled.
  final int places;

  /// How long a connection may go without sending, before it sends a ping.
  final Duration pingInterval;

  /// How long a connection may go without hearing anything, pings included,
  /// before it is dropped. It doesn't count while the app is slow to take a
  /// message, since then the fault is this end's.
  final Duration silence;

  /// How long a connection must go without a sync message, pings not
  /// counting, before it gives up its place to a new one when all are taken.
  final Duration idleTime;
}
