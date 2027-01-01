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
    this.callerTime = defaultCallerTime,
    this.failedCalls = defaultFailedCalls,
    this.failureWindow = defaultFailureWindow,
    this.addressesRemembered = defaultAddressesRemembered,
    this.places = defaultPlaces,
    this.pingInterval = defaultPingInterval,
    this.silence = defaultSilence,
    this.idleTime = defaultIdleTime,
    this.callsInProgress = defaultCallsInProgress,
    this.failedKnocks = defaultFailedKnocks,
    this.firstWait = defaultFirstWait,
    this.longestWait = defaultLongestWait,
    this.membersRemembered = defaultMembersRemembered,
    this.missTime = defaultMissTime,
    this.retryJitter = defaultRetryJitter,
    this.refreshInterval = defaultRefreshInterval,
    this.unsentMessages = defaultUnsentMessages,
    this.appQuestions = defaultAppQuestions,
    this.knownAddresses = defaultKnownAddresses,
    this.addressesPerName = defaultAddressesPerName,
    this.lookupTime = defaultLookupTime,
    this.lookupsInProgress = defaultLookupsInProgress,
  });

  /// The default for [unprovedCalls].
  static const defaultUnprovedCalls = 16;

  /// The default for [unprovedFromOneAddress].
  static const defaultUnprovedFromOneAddress = 4;

  /// The default for [handshakeTime], also the default deadline for a call.
  static const defaultHandshakeTime = Duration(seconds: 10);

  /// The default for [callerTime].
  static const defaultCallerTime = Duration(seconds: 3);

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

  /// The default for [callsInProgress].
  static const defaultCallsInProgress = 4;

  /// The default for [failedKnocks]: half of [defaultFailedCalls], so a caller
  /// never trips the limit of an honest peer that keeps the defaults.
  static const defaultFailedKnocks = 15;

  /// The default for [firstWait].
  static const defaultFirstWait = Duration(seconds: 30);

  /// The default for [longestWait].
  static const defaultLongestWait = Duration(hours: 1);

  /// The default for [membersRemembered].
  static const defaultMembersRemembered = 4096;

  /// The default for [missTime].
  static const defaultMissTime = Duration(hours: 1);

  /// The default for [retryJitter].
  static const defaultRetryJitter = Duration(seconds: 30);

  /// The default for [refreshInterval].
  static const defaultRefreshInterval = Duration(hours: 1);

  /// The default for [unsentMessages].
  static const defaultUnsentMessages = 4;

  /// The default for [appQuestions].
  static const defaultAppQuestions = 16;

  /// The default for [knownAddresses].
  static const defaultKnownAddresses = 64;

  /// The default for [addressesPerName].
  static const defaultAddressesPerName = 4;

  /// The default for [lookupTime].
  static const defaultLookupTime = Duration(seconds: 10);

  /// The default for [lookupsInProgress].
  static const defaultLookupsInProgress = 4;

  /// Calls being answered whose callers have not yet proved themselves.
  final int unprovedCalls;

  /// How many of those may come from one address.
  final int unprovedFromOneAddress;

  /// How long a caller has to prove itself, from when it gets a place.
  final Duration handshakeTime;

  /// How long an answering device waits for each of a caller's handshake
  /// messages, its knock and then its confirmation. A caller sends each as
  /// soon as it can, so one that says nothing holds a place only this long,
  /// not the whole [handshakeTime].
  final Duration callerTime;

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

  /// Calls this device is making at once, across all addresses. A round to
  /// one address makes one at a time.
  final int callsInProgress;

  /// Knocks this device lets fail at one address in a [failureWindow]. Once
  /// they have, its round there pauses until the window ends, rather than
  /// risk the other side refusing it unread and counting real members missed.
  final int failedKnocks;

  /// The wait after a round to an address where nothing answered, doubling
  /// after each such round to [longestWait]. Rounds to one address also start
  /// at most once in this time, whatever starts them.
  final Duration firstWait;

  /// The longest wait before calling an address again.
  final Duration longestWait;

  /// The most members this device remembers as not at an address, and the
  /// most it holds back from calling after they lost their place. The oldest
  /// is forgotten first.
  final int membersRemembered;

  /// How long a member is remembered as not at an address.
  final Duration missTime;

  /// The most added at random to [idleTime] before calling again for a member
  /// that lost its place, so that two devices seldom call each other at once.
  final Duration retryJitter;

  /// How often every known address is tried again, for the members that
  /// aren't connected or remembered as not there.
  final Duration refreshInterval;

  /// Messages one connection holds that haven't left yet, a ping among them
  /// counting too. Past that, the app's send is refused until one leaves, so
  /// a peer that stops reading can't make this device hold more. Pings go one
  /// at a time, so at most one more is held.
  final int unsentMessages;

  /// Questions about calls the app hasn't answered yet, in each of the two
  /// places that ask: while answering a knock, and when taking a proved call.
  /// Those still waiting count after their call is given up, since the app's
  /// work can't be stopped, and past this many, calls are refused at once.
  final int appQuestions;

  /// Addresses the app gives to call, kept until it removes them. Past that,
  /// the oldest learned one is dropped, or if none was learned, the oldest.
  final int knownAddresses;

  /// Of the addresses a host name gives, how many are called.
  final int addressesPerName;

  /// How long a host name's lookup may take.
  final Duration lookupTime;

  /// Lookups at once. One that ran out of time still counts until it ends,
  /// since the system can't be made to stop it.
  final int lookupsInProgress;
}
