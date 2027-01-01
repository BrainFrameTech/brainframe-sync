# brainframe_sync

The peer-to-peer sync protocol for
[BrainFrame](https://github.com/BrainFrameTech/brainframe), as a standalone
Dart package. It is meant to exchange signed, encrypted edit records between
peers that keep the same [`crdt_lf`](https://pub.dev/packages/crdt_lf)
documents.

> **Status: early.** Two devices can find each other, connect, and sync
> made-up notes and files, but key rotation, membership changes and snapshots
> aren't designed yet. The protocol will be unstable and unreviewed for some
> time. Do not use it for real data.

## What it covers

The package handles networking and record checking. For each record that
arrives, it tells the app whether to accept, quarantine, hold or reject it, and
why.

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
Dart can't follow. The Flutter plugin
[`brainframe_sync_flutter`](brainframe_sync_flutter/README.md) handles them.

## Using it

The app starts a `SyncPeer` with its engrams, a `ConnectionPolicy` that says
who is a member, and a way to find other devices:

```dart
final peer = await SyncPeer.start(
  engrams: () => [(ensemble: ensemble, key: connectionKey)],
  policy: policy,
  discovery: MdnsDiscovery(),
  onConnection: (connection) {
    // Ready: send and receive sync messages over it.
  },
  onAppError: (error, stack) {
    // An error from the policy, which ended the call it came up in.
  },
);
```

The app then tells it when it has something to send (`wantsToSend`), when
membership changes (`membershipChanged`), and when the device moves to another
network or wakes (`networkChanged`).

Devices discovery can't find, such as one on another network, are called at an
address or host name the app gives, saying whether a person entered it:

```dart
peer.addKnownAddress('sync.example.org', 7400,
    source: AddressSource.enteredByPerson);
```

A peer in a data center starts with `hosted: true`, and no discovery. It then
calls an address learned from anywhere but a person only if it is public, so
nobody can aim it at the services inside its network.

## Try it

Run this on two devices on the same network. Each lists the other:

```bash
dart run example/discover.dart
```

This one connects them. Each prints its connection key: paste each into the
other, then type messages back and forth:

```bash
dart run example/connect.dart
```

Between networks, or without discovery, give one a fixed port and the other
its address:

```bash
dart run example/connect.dart --port 7400 --no-discovery
dart run example/connect.dart --call 192.0.2.7:7400 --no-discovery
```

This one syncs made-up notes and files between devices, up to 32, each with
its own folder for the files it receives and a name to tell it by:

```bash
dart run example/sync.dart --out received-a --name a
```

Press Enter on the first to make an engram. To bring in another, type `peer`
on any device already in it, paste the invite it prints into the new one, and
paste the reply back after `peer`. Then `note shop milk` on one shows up in
`show shop` on the rest, `file <path>` sends a file, `directory <path>` a
whole directory as it stands, and `offline` and `online` let you edit apart
and watch the edits merge. Devices pass on what they receive, so two that
never meet still sync through a third. Each line
starts with the time, for a rough idea of how long things take to cross. The
comment at the top of [`example/sync.dart`](example/sync.dart) lists every
command and option, and how to run many devices on one machine.

## Development

The [`Makefile`](Makefile) is the way in. Run `make` to list its targets.

```bash
make setup    # install what is missing and wire the git hooks
make check    # run every check CI runs
```

`make setup` sets up the machine:

- On Debian or Ubuntu it runs an Ansible playbook,
  [`ansible/dev-environment.yml`](ansible/dev-environment.yml). Install the
  two tools it starts from first: `sudo apt install ansible make`.
- On Windows it runs [`scripts/install.ps1`](scripts/install.ps1), which also
  installs make. The first time, run the script itself from PowerShell, in the
  checkout:

  ```powershell
  powershell -NoProfile -ExecutionPolicy Bypass -File scripts\install.ps1
  ```

  After that, run make from Git Bash.

Either way it installs Node, pre-commit and markdownlint-cli2 if they are
missing. If you have no Flutter, Linux setup installs the version CI uses, and
Windows setup says how to. A Flutter you already have is never changed: if it
is the wrong version, setup stops and says how to switch it. Then it fetches
the packages and installs the git hooks. On Linux it also adds a block to
`~/.profile` that puts these tools on your `PATH`. `make setup-check` reports
what setup would change, and changes nothing.

Two tools are optional, and setup only reports them:

- Rust 1.87 or later runs `make interop`, which checks our handshake against
  [snow](https://github.com/mcginty/snow), another Noise implementation. Some
  distributions package an older one; [rustup](https://rustup.rs) has the
  current one.
- The Android SDK builds the plugin's example app (`make example-apk`).
  Android Studio installs it.

macOS isn't covered yet. There, install Flutter 3.44.4, which brings Dart
3.12.2, then Node 20 or later, [pre-commit](https://pre-commit.com) and
[markdownlint-cli2](https://github.com/DavidAnson/markdownlint-cli2), then run:

```bash
dart pub get
pre-commit install --hook-type pre-commit --hook-type pre-push
make check
```

Changes reach `main` through a branch and a pull request.

## License

[Mozilla Public License 2.0](LICENSE). You can use the package in an app under
another license, including GPLv3. If you distribute changed versions of these
files, you must make their source available under the MPL.
