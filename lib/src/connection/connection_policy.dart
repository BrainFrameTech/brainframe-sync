// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'connection_key.dart';
import 'ensemble_id.dart';

/// What the app says about a key that a caller has identified itself with.
enum Standing {
  /// A member of the ensemble.
  member,

  /// Someone who may only accept an invitation. The sync layer must limit what
  /// it sends them.
  invited,

  /// Anyone else, including a removed member. The call is refused without a
  /// word.
  stranger,
}

/// The app's answer to who may connect. This package keeps no membership list.
abstract interface class ConnectionPolicy {
  /// The standing of [key] in [ensemble].
  ///
  /// Asked before the caller has proved it holds [key]: a recorded first
  /// message can be sent again by anyone. So the answer must not change
  /// anything, or be shown to anyone, until the connection is proved.
  Future<Standing> standingOf(EnsembleId ensemble, ConnectionKey key);

  /// The connection keys of the members of [ensemble] that this device may
  /// call, its own included or not. Read a few at a time, so the list is never
  /// held whole.
  Stream<ConnectionKey> membersOf(EnsembleId ensemble);
}
