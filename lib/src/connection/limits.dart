// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

/// The limits on calls from other devices (docs/design/connection.md,
/// decision 9).
///
/// They are private to each device, so the defaults can change freely. They
/// exist for tests, and for a device that needs to be stricter.
final class ConnectionLimits {
  /// The defaults, unless given.
  const ConnectionLimits({
    this.unprovedCalls = 16,
    this.unprovedFromOneAddress = 4,
    this.handshakeTime = const Duration(seconds: 10),
    this.failedCalls = 30,
    this.failureWindow = const Duration(minutes: 1),
    this.addressesRemembered = 256,
  });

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
}
