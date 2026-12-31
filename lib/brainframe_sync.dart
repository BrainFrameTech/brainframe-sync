// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

/// Peer-to-peer sync protocol for `crdt_lf` documents.
///
/// This package covers networking and record checking. It never reads or
/// writes storage: the app does that, acting on what the package reports.
///
/// A [SyncPeer] finds and connects to the other devices of an engram. Over
/// each [Connection] to a member, a [RecordSession] moves edit records,
/// sealed with [sealEditRecord] and checked by a [RecordChecker], works out
/// what each side is missing through the app's [NoteIndex], and moves files
/// with [RecordSession.fetchFile].
///
/// The wire format is version 0 and promises no compatibility, and the
/// design questions about key rotation, membership and snapshots are open:
/// until they are answered, this package must not sync anyone's real
/// notes.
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
export 'src/records/catch_up.dart'
    show
        CatchUpResult,
        NoteIndex,
        NoteSummary,
        VersionEntry,
        bucketCount,
        bucketOf;
export 'src/records/document_id.dart';
export 'src/records/engram_limits.dart';
export 'src/records/file_seal.dart' show FileName, fileName;
export 'src/records/file_transfer.dart'
    show FileOutcome, FileResult, FileSink, FileStore, FileTarget, FileWant;
export 'src/records/record_budget.dart';
export 'src/records/record_check.dart'
    show
        RecordCheck,
        RecordCheckUnanswered,
        RecordChecker,
        RecordPolicy,
        Signer,
        Verdict,
        VerdictReason,
        WriterStanding;
export 'src/records/record_format.dart'
    show Dependency, RecordHash, RecordHeader, maxDependencies;
export 'src/records/record_keys.dart'
    show EngramKey, KeyId, SigningKey, SigningKeyPair;
export 'src/records/record_seal.dart' show SealedRecord, sealEditRecord;
export 'src/records/record_session.dart'
    show
        OtherVersion,
        RecordLimits,
        RecordSession,
        RecordStore,
        SessionEnd,
        SessionEnded,
        maxOffersWaiting;
export 'src/records/record_transport.dart'
    show
        NotWanted,
        OfferEntry,
        RecordAnswer,
        Refusal,
        Refused,
        Stored,
        maxOfferEntries;
export 'src/sync_peer.dart';
