# Peer discovery

- **Status:** agreed on 2026-12-15
- **Answers for the threat model:** T18, T41, N77 and N78, in brainframe's
  `docs/p2p-sync/`

## What it does

Discovery answers one question: *which addresses on this network might have a
peer worth connecting to?* It announces this device, listens for others, and
reports candidates as they appear and disappear.

It does not say who a candidate is. Anyone on the network can send a false
announcement, so a candidate is only a hint. Identity is proved by the
connection handshake, which is the next piece of work.

## Decisions

### 1. Use mDNS with DNS-SD

These are the standard ways to find services on a local network (RFC 6762 and
RFC 6763). Phones provide them as system services, which matters because iOS
restricts apps that send multicast themselves. A broadcast format of our own
would need special permission there.

### 2. Announce as little as possible

| Announced | Value | Why it is needed |
| --- | --- | --- |
| Service type | `_brainframe._tcp` | Peers have to recognize each other |
| Instance and host name | 16 random bytes, in hex | mDNS requires a unique name |
| Port | The listening port | Needed to connect |
| Address | This device's address on that network | Phones' system services need it; every packet already shows it |
| `v` | Discovery version, `0` | Lets the format change later |

It never includes the device name, peer ID, ensemble ID, engram name, public
key or app version.

The random name changes each time discovery starts and each time the device
changes network. It is never stored.

**What a listener still learns:** that a device at this address runs
BrainFrame, and when. The device's hardware address, or the name its operating
system announces, may still identify it across networks. We can't prevent
that. The app should run discovery only while sync is turned on.

### 3. One announcement per device, not per engram

A peer is one copy of one engram, so a device with three engrams is three
peers. Announcing each would tell the whole network how many engrams a person
keeps. Instead the device announces one port, and the handshake settles which
engram a connection is for.

### 4. Use the address a packet came from

An announcement can claim any address, including one that points a peer at a
service on its own machine. Discovery ignores the claimed address and uses the
packet's real source address with the announced port.

This stops working through an mDNS reflector, which repeats announcements
between networks. Those setups use a known address instead. A phone's system
service may not reveal the source, so that version has to rely on the next rule.

Only private IPv4 addresses (10/8, 172.16/12 and 192.168/16) are accepted. The
mDNS port can also receive packets sent directly from outside the network, and
Dart can't tell those apart. Networks that give devices public addresses, such
as some universities, need a known address instead.

**This rule covers discovery only.** It does not limit which addresses a peer
can connect to or accept connections from:

- A hosted peer, such as the blind peer service, is reached at a known address.
  The connection layer has to accept public addresses, and needs its own
  protection against being pointed at internal ones.
- A hosted peer should not run discovery. It has no local peers to find, and
  would only announce itself to its neighbours in the data center.
- IPv6 needs a different check, because devices on a home network normally have
  public IPv6 addresses.

### 5. Limit everything a stranger controls

| Limit | Starting value |
| --- | --- |
| Packet size | 9000 bytes, the mDNS maximum |
| Records read from one packet | 64 |
| Candidates from one address | 8 |
| Candidates in total | 64 |
| Candidate lifetime | 120 seconds unless announced again |

- Compressed names may only point backwards, so a packet cannot cause a loop.
- A malformed packet is dropped and counted. It never throws to the app.
- When the table is full, new candidates are ignored.
- Anyone can forge a goodbye, so one removes a candidate but never closes a
  connection.

**What remains:** an attacker on the network can forge source addresses and
fill the table, hiding real peers. Connecting to a known address still works.
Limiting how many candidates are *tried* belongs to the connection work.

**Why the candidate limits are low.** They are estimates. Memory is not the
reason: each candidate is an address we may try to connect to, which costs real
work on a Raspberry Pi. They are private to each device, so they can change
after trying real networks without breaking anything between peers.

**Where 64 is too few.** At a conference with more than 64 BrainFrame devices on
one network, strangers could fill the table before a person's own devices
appear. A bigger table would still mean trying every stranger. The fix is the
recognition tag described under "Settled in review". Until then, connecting to a
known address avoids the problem.

### 6. Write our own small mDNS code

We need only four record types, and this parser reads data from strangers
before anything is authenticated.

| Package | Why not |
| --- | --- |
| `multicast_dns` | Finds services but cannot announce them |
| `bonsoir`, `nsd` | Need Flutter, so a headless peer can't use them |
| `mdns_dart` 2.2.2 | See below |

From reading its source, `mdns_dart` answers queries but never announces itself
unprompted or says goodbye. It uses the claimed address, and the table it fills
from replies has no limit. Fixing those would mean replacing most of it.

### 7. One interface, an implementation for each platform

Discovery is an interface. Its implementations:

| Implementation | For | Package |
| --- | --- | --- |
| `MdnsDiscovery`, mDNS in plain Dart | Desktops, the Raspberry Pi, headless peers | `brainframe_sync` |
| `InMemoryNetwork` | Tests | `brainframe_sync` |
| `AndroidDiscovery` | Android | `brainframe_sync_flutter` |
| `IosDiscovery` | iOS | `brainframe_sync_flutter` |

The phone versions need Flutter to reach Kotlin and Swift, so they live in a
separate plugin package in `brainframe_sync_flutter/`. `brainframe_sync` stays
pure Dart. `createPeerDiscovery()` in the plugin picks the right one.

```dart
abstract interface class PeerDiscovery {
  /// Candidates appearing and disappearing.
  Stream<DiscoveryEvent> get events;

  /// Announces [port] under a new random name and starts listening.
  Future<void> start({required int port});

  /// Says goodbye and stops listening.
  Future<void> stop();
}

sealed class DiscoveryEvent {}        // CandidateFound, CandidateLost

final class Candidate {
  final String name;                  // random, not an identity
  final InternetAddress address;
  final int port;
}
```

Connecting to a known address needs no discovery. The app passes that address
straight to the connection layer.

### 8. Android runs our own mDNS code

Android lets apps send and receive multicast, so `AndroidDiscovery` reuses
`MdnsDiscovery`, with its tests and limits. It adds three things:

- **Permission.** From Android 17, an app that targets Android 17 needs the
  `ACCESS_LOCAL_NETWORK` permission, which the user grants, for any local
  network traffic. That includes mDNS and every later connection to a peer, so
  Android's own discovery service would not avoid it. The plugin asks when
  discovery starts. Apps that target older versions must not declare it.
- **A multicast lock.** Many phones drop multicast packets to save battery
  unless an app holds one. It is held only while discovery runs.
- **Wi-Fi and Ethernet only.** Discovery uses only interfaces named like Wi-Fi,
  Ethernet or the phone's own hotspot, so a phone never announces itself on its
  mobile data network. Dart gets no interface types, only names.

Android's own mDNS service shares port 5353 with us, at least on the Android 16
emulator. If a real phone ever refuses, the fallback is Android's discovery
service, `NsdManager`.

### 9. iOS uses Bonjour

iOS lets an app send its own multicast packets only with an entitlement that
Apple has to approve. Bonjour, the system's mDNS service, needs no entitlement
for a named service type like ours. `IosDiscovery` asks Bonjour to announce and
browse, using its C interface (`dns_sd`), which can announce a port that Dart
owns.

- The app lists `_brainframe._tcp` under `NSBonjourServices` and explains its
  use under `NSLocalNetworkUsageDescription`. iOS asks the user the first time.
  A refusal reaches the app as `LocalNetworkAccessDenied`.
- The announcement is the same as on other platforms. Left to itself, Bonjour
  would name the phone's own host, which is often based on the owner's name,
  so the plugin registers an address record for the random name and announces
  that instead. Bonjour sends it, so goodbyes and repeats follow its timing.
- **Bonjour reports announced addresses, not where packets came from**, so
  decision 4 can't apply. The private address rule is the only check, as
  decision 4 foresaw.
- Bonjour reports removals itself, so candidates have no lifetime on iOS.
- The Swift side follows at most 64 peers and looks up at most 16 at once,
  matching the Dart limits. Each lookup gives up after 5 seconds. A peer that
  appears while 16 lookups are in progress is skipped until it announces itself
  again after a restart, so a crowd arriving at once can hide some peers.

## What has been tested

On Linux, with real sockets:

- Two links exchanged a packet on the loopback interface while the system's own
  mDNS service was running. This is an automated test.
- Two copies of the demo, in containers on an isolated network, found each
  other, noticed a clean stop, and reconnected under a new name after one
  changed address.

A device that changes address can't always say goodbye from the old one, so the
old candidate may stay listed for up to 2 minutes.

On a real local network, by hand on 2026-12-16: the demo ran on two Linux
machines, a Windows virtual machine and a Raspberry Pi. All of them saw the
others appear and disappear.

On two Android 16 emulators sharing a virtual Wi-Fi network, on 2026-12-17:
the example app on each found the other, and reported it lost when it stopped.
Our socket shared port 5353 with Android's own mDNS service, and the multicast
lock was held only while discovery ran. Each emulator also has an `eth0`
interface of its own, which the filter accepts.

On a real phone, by hand on 2026-12-20: the example app on a Pixel 11 Pro XL with
Android 17 and the demo on a Linux desktop saw each other appear and disappear,
through several stops and starts on each side. The app targeted Android 16, so
Android did not require the local network permission.

Untested: the Android 17 permission prompt, macOS and iOS. The iOS code is
compiled by CI on a Mac, but has not run.

## How we will know it works

- Parser tests: truncated packets, name loops, oversized counts, random bytes
- Table tests: limits, expiry, forged goodbyes, a flood of fake peers
- The announcement contains only the fields in decision 2
- A command-line demo lists peers as they come and go, run by hand between a
  desktop and a Raspberry Pi

The first version is IPv4 only. IPv6 follows once that works.

## Settled in review

1. **Members don't recognize each other before connecting, for now.** A device
   tries every BrainFrame device on the network, including strangers' in a
   café. A short tag made from a secret the ensemble shares would fix it. It
   waits for the key design, and a removed peer could still recognize the tag
   until the key changes.
2. **Revealing that a device runs BrainFrame is accepted.** A vaguer service
   name would hide little, because the source is public. This still has to be
   recorded under N77 in brainframe.
3. **One announcement per device.** It hides the number of engrams. Every
   engram on a device then shares one listening port.
