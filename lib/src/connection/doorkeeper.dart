// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:async';
import 'dart:io';

import 'byte_reader.dart';
import 'connection_key.dart';
import 'connection_policy.dart';
import 'ensemble_id.dart';
import 'handshake.dart';
import 'knock.dart';
import 'limits.dart';
import 'line.dart';

/// A call this device answered, whose caller has proved itself. Whoever
/// receives it owns the [line], and reads from it through [input] alone, which
/// may already hold the caller's next bytes.
typedef AnsweredCall = ({
  ProvedPeer peer,
  Standing standing,
  Line line,
  ByteReader input,
});

/// Answers incoming calls within the limits of decision 9.
///
/// In this order, a call:
///
/// 1. is refused unread if its address failed too often lately, or if there
///    are already too many unproved calls, in all or from its address;
/// 2. takes a place, and its time to prove itself starts;
/// 3. reads the knock, which takes no turn, so a silent caller holds up nobody;
/// 4. waits its turn to compute the answer, one call at a time;
/// 5. is proved when its next message can be read, and handed to [onAnswered].
///
/// A refused or failed call is ended without a word, and counts as a failure.
/// An error from the app's policy fails the call too, and goes to
/// `onAppError`.
final class Doorkeeper implements CallAnswerer {
  /// Answers calls for the engrams that the policy lets each caller reach.
  ///
  /// With `connected`, a knock is answered for an engram already connected to
  /// its caller only if no other is left, as [answerCall] does.
  Doorkeeper({
    required this._engrams,
    required this._policy,
    required this._onAnswered,
    required this._onAppError,
    this.limits = const ConnectionLimits(),
    this._connected,
  }) : _failures = _FailureCounts(limits);

  /// The limits applied.
  final ConnectionLimits limits;

  final Iterable<LocalEngram> Function() _engrams;
  final ConnectionPolicy _policy;
  final void Function(AnsweredCall call) _onAnswered;
  final void Function(Object error, StackTrace stack) _onAppError;
  final bool Function(EnsembleId ensemble, ConnectionKey caller)? _connected;
  final _FailureCounts _failures;
  final _unproved = <_Attempt>{};
  final _fromAddress = <InternetAddress, int>{};
  late final _turns = _OneAtATime(limits.appQuestions);
  var _closed = false;

  /// How many calls are waiting to prove themselves.
  int get unproved => _unproved.length;

  /// How many addresses have failures counted against them.
  int get addressesWithFailures => _failures.length;

  /// Takes a call that has just arrived on [line].
  @override
  void admit(Line line) {
    final address = line.address;
    if (_closed ||
        _failures.refuses(address) ||
        _unproved.length >= limits.unprovedCalls ||
        (_fromAddress[address] ?? 0) >= limits.unprovedFromOneAddress) {
      line.destroy();
      return;
    }
    final attempt = _Attempt(line);
    _unproved.add(attempt);
    _fromAddress[address] = (_fromAddress[address] ?? 0) + 1;
    attempt.deadline = Timer(
      limits.handshakeTime,
      () => _fail(attempt, counts: timedOutCounts),
    );
    unawaited(_answer(attempt));
  }

  /// Stops answering, and ends every call not yet proved. Calls already
  /// handed to `onAnswered` are not touched.
  @override
  void close() {
    _closed = true;
    for (final attempt in [..._unproved]) {
      _end(attempt);
      attempt.line.destroy();
    }
    _failures.clear();
  }

  Future<void> _answer(_Attempt attempt) async {
    final input = ByteReader(attempt.line.input);
    final ({ProvedPeer peer, Standing standing})? answered;
    try {
      answered = await answerCall(
        input: input,
        output: attempt.line,
        engrams: _engrams(),
        policy: _policy,
        compute: <R extends Object>(work) => _turns.run(work, attempt.ended),
        givenUp: attempt.ended,
        connected: _connected,
      );
    } catch (error, stack) {
      _fail(attempt);
      _onAppError(error, stack);
      return;
    }
    if (!_unproved.contains(attempt)) return;
    if (answered == null) {
      _fail(attempt);
      return;
    }
    _end(attempt);
    _onAnswered((
      peer: answered.peer,
      standing: answered.standing,
      line: attempt.line,
      input: input,
    ));
  }

  /// How many failures a call that runs out of time counts as. An honest
  /// call that fails ends at once; one that holds its place until the clock
  /// runs out is what keeps others from their places, and an address holding
  /// all of its own gets refused in its second round of them.
  static const timedOutCounts = 5;

  void _fail(_Attempt attempt, {int counts = 1}) {
    if (!_unproved.contains(attempt)) return;
    _end(attempt);
    attempt.line.destroy();
    if (!_closed) _failures.add(attempt.line.address, counts);
  }

  /// Frees the attempt's place, whether it was proved or not.
  void _end(_Attempt attempt) {
    _unproved.remove(attempt);
    attempt.deadline?.cancel();
    attempt._ended.complete();
    final address = attempt.line.address;
    final left = _fromAddress[address]! - 1;
    if (left == 0) {
      _fromAddress.remove(address);
    } else {
      _fromAddress[address] = left;
    }
  }
}

final class _Attempt {
  _Attempt(this.line);

  final Line line;
  Timer? deadline;
  final _ended = Completer<void>();

  /// Completes when the attempt is proved, fails or is ended.
  Future<void> get ended => _ended.future;
}

/// Runs work one piece at a time, in the order asked, with at most [_most]
/// pieces still running, those given up included.
final class _OneAtATime {
  _OneAtATime(this._most);

  final int _most;
  Future<void> _last = Future.value();
  var _running = 0;

  /// Runs [work] after everything asked for before it, unless [ended]
  /// completes first, which gives it up and returns null.
  ///
  /// If [ended] completes while [work] runs, the next piece starts without
  /// waiting for it: work that never finishes, such as an app that never
  /// answers, holds the turn no longer than the caller's time to prove itself.
  /// Work given up still runs until it reaches a point where it can stop, so
  /// while [_most] pieces are still running, more are given up at once.
  Future<R?> run<R extends Object>(
    Future<R?> Function() work,
    Future<void> ended,
  ) async {
    final before = _last;
    final done = Completer<void>();
    _last = done.future;
    try {
      final turn = await Future.any([
        before.then((_) => true),
        ended.then((_) => false),
      ]);
      if (!turn || _running >= _most) return null;
      _running++;
      final running = work().whenComplete(() => _running--);
      return await Future.any([running, ended.then((_) => null)]);
    } finally {
      // A piece given up early still makes the next wait for those before it.
      unawaited(before.whenComplete(done.complete));
    }
  }
}

/// Failed calls for each address, each counted over a window from its first
/// failure. Holds at most [ConnectionLimits.addressesRemembered] addresses.
final class _FailureCounts {
  _FailureCounts(this._limits);

  final ConnectionLimits _limits;
  // In the order first seen, so the first is the oldest.
  final _counts = <InternetAddress, ({int count, Timer window})>{};

  int get length => _counts.length;

  bool refuses(InternetAddress address) =>
      (_counts[address]?.count ?? 0) >= _limits.failedCalls;

  void add(InternetAddress address, int counts) {
    final known = _counts[address];
    if (known != null) {
      _counts[address] = (count: known.count + counts, window: known.window);
      return;
    }
    if (_counts.length >= _limits.addressesRemembered) {
      final oldest = _counts.keys.first;
      _counts.remove(oldest)!.window.cancel();
    }
    _counts[address] = (
      count: counts,
      window: Timer(_limits.failureWindow, () => _counts.remove(address)),
    );
  }

  void clear() {
    for (final entry in _counts.values) {
      entry.window.cancel();
    }
    _counts.clear();
  }
}
