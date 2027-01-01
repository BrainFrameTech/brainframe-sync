# brainframe_sync

The networking half of BrainFrame's peer-to-peer sync, as a standalone, pure
Dart package. It will be published on pub.dev; until then, BrainFrame is to use
it from a checkout next to its own.

Like BrainFrame, this is a deliberate experiment in AI-authored software:
Claude writes every line, and the human directs, reviews and decides.

## The boundary

This package does networking and record checking. The app does storage and
merging.

- **Never touch storage.** No files, directories or databases in `lib/`. File
  contents pass through as streams, never as paths.
- **Report, don't act.** Each incoming record gets a verdict (accepted,
  quarantined, pending, duplicate, conflicting or rejected) and a reason. The
  app acts on it.
- **Ask the app for state.** The membership list, removal sets, known edit IDs
  and keys are read through interfaces that the app implements.
- **Acknowledge only what is saved.** Tell the other peer a record was received
  only after the app confirms that it is stored.
- **Use `crdt_lf` for its types only**, through `lib/src/crdt_types.dart`:
  `Change`, `OperationId`, `PeerId`, `VersionVector` and `HybridLogicalClock`.
  Never `CRDTDocument`, text handlers, snapshot imports or `crdt_lf_sqlite`.
  The examples play the app, so they may merge with `crdt_lf` and keep files;
  `lib/` never does.
- **The wire format is ours**, with its own version number. An edit record has
  a signed header that every member can read, and an encrypted body holding one
  `crdt_lf` change. After decrypting, check that the edit ID and dependencies
  in the header match the ones in the body.

`test/boundary_test.dart` checks the parts of this that can be checked.

The Flutter plugin in `brainframe_sync_flutter/` holds what needs Flutter: the
Android and iOS code. Its folder name must match its package name, or Swift
Package Manager refuses it. It follows the same boundary, and anything
that doesn't need Flutter belongs in the core package.

## Design documents

They live in the brainframe repo, under `docs/p2p-sync/`, usually checked out at
`../brainframe/docs/p2p-sync/`. `06-brainframe-protocol.md` is the protocol
draft and `review-notes.md` holds the open decisions (the `N` numbers).

The threat model is paused, not finished. Build what is settled enough to
build, and send what that teaches back to `review-notes.md`. The wire format is
version 0 and promises no compatibility.

Do not build these until their design questions are answered:

- conflicting key rotations (N89)
- concurrent membership changes (N90)
- merging removal sets (N92)
- snapshot agreement (N94)

Until then, this package must not sync anyone's real notes.

## Licensing

- The package is MPL-2.0. Every source file starts with the MPL notice.
- BrainFrame is GPLv3. Do not copy code from it without asking: only its
  copyright holder can relicense it.
- The any-sync protocol and its MIT-licensed code are fine to study. Never
  read or copy Anytype's client code (anytype-ts, -swift, -kotlin or
  anytype-heart), which is source-available, not open source.
- Dependencies must be under a license compatible with MPL-2.0 and GPLv3.
