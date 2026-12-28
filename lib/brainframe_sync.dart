// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

/// Peer-to-peer sync protocol for `crdt_lf` documents.
///
/// This package covers networking and record checking. It never reads or
/// writes storage: the app does that, acting on what the package reports.
library;

export 'src/connection/connection.dart' show Connection, maxSyncMessage;
export 'src/connection/connection_key.dart';
export 'src/connection/connection_policy.dart';
export 'src/connection/ensemble_id.dart';
export 'src/connection/knock.dart' show LocalEngram;
export 'src/connection/known_address.dart' show AddressSource, isPublicAddress;
export 'src/connection/limits.dart';
export 'src/crdt_types.dart';
export 'src/discovery/announcement.dart';
export 'src/discovery/candidate_table.dart';
export 'src/discovery/in_memory_discovery.dart';
export 'src/discovery/mdns_discovery.dart' show MdnsDiscovery;
export 'src/discovery/peer_discovery.dart';
export 'src/sync_peer.dart';
