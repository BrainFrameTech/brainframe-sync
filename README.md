# brainframe_sync

The peer-to-peer sync protocol for
[BrainFrame](https://github.com/BrainFrameTech/brainframe), as a standalone
Dart package. It is meant to exchange signed, encrypted edit records between
peers that keep the same [`crdt_lf`](https://pub.dev/packages/crdt_lf)
documents.

> **Status: just started.** Peers can find each other on a local network, but
> not connect or sync yet. The protocol will be unstable and unreviewed for some
> time. Do not use it for real data.

## What it covers

The package handles networking and record checking. For each record that
arrives, it will tell the app whether to accept, quarantine, hold or reject it,
and why.

It does not store anything or merge edits. The app owns its files, database and
documents, and acts on what the package reports.

The package is pure Dart with no Flutter dependency, so it can also run in a
peer that has no user interface.

## Design

The design documents live in the BrainFrame repository, under
[`docs/p2p-sync`](https://github.com/BrainFrameTech/brainframe/tree/main/docs/p2p-sync).
The threat model and the protocol are both drafts.

## Phones

Android and iOS each have their own rules for the local network, which plain
Dart can't follow. The Flutter plugin in [`flutter/`](flutter/README.md),
`brainframe_sync_flutter`, handles them.

## Try it

Run this on two devices on the same network. Each lists the other:

```bash
dart run example/discover.dart
```

## Development

You need Dart 3.12.2, Node 20 or later,
[pre-commit](https://pre-commit.com) and
[markdownlint-cli2](https://github.com/DavidAnson/markdownlint-cli2).

```bash
dart pub get
pre-commit install --hook-type pre-commit --hook-type pre-push
dart run tool/coverage.dart   # runs the tests and checks coverage
```

Changes reach `main` through a branch and a pull request.

## License

[Mozilla Public License 2.0](LICENSE). You can use the package in an app under
another license, including GPLv3. If you distribute changed versions of these
files, you must make their source available under the MPL.
