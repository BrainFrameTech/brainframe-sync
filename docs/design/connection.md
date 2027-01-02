# Connecting to a peer

- **Status:** agreed on 2026-12-20; how duplicates are settled (decision 6)
  changed on 2026-12-22, to be reviewed
- **Answers for the threat model:** T16, T41, T60 and N99, and part of N108, in
  brainframe's `docs/p2p-sync/`
- **Leaves open:** N85 and N96 (joining), N90 (membership conflicts), N97 and
  N100 (changing keys)

## What it does

Discovery gives us addresses that *might* have a peer. This layer turns an
address into a private connection to a peer whose identity is proved, or into
nothing.

It answers two questions: *does the other end hold the key it claims?* and *does
the app want to talk to that key?* It carries messages but doesn't know what
they mean. Sync messages get their own note.

## The problem that shapes the design

A device has one port for all its engrams, and discovery hides who it is. So
when two devices connect, neither knows who the other is or which engram the
connection is for. Whoever says so first may be telling a stranger.

## Decisions

### 1. Never invent cryptography

| Layer | Where it comes from |
| --- | --- |
| Primitives: key exchange, encryption, hashing | A library, always |
| Handshake design: how they combine | Noise, a published protocol, always |
| Handshake code | Ours, because no existing package fits (decision 3) |
| Who is allowed in, limits, timeouts | Ours |

### 2. Use Noise, not TLS

Noise is a published set of handshakes built from a few standard primitives.
WireGuard and WhatsApp use it.

TLS was the first choice, because Dart includes it. It failed in tests with
Dart's own TLS sockets:

- A server refuses any client certificate it wasn't told to trust beforehand,
  and offers no way to check the key ourselves.
- It refused Ed25519 certificates completely.
- Dart offers no value that identifies a TLS session, so an identity check done
  inside the connection can't be tied to it. N99 requires that.
- Certificates have expiry dates, and a Raspberry Pi may not know the time.

### 3. Write the handshake on top of `cryptography`

The [`cryptography`](https://pub.dev/packages/cryptography) package (Apache-2.0)
supplies the primitives in plain Dart, so it also runs on a headless peer.
BrainFrame has no cryptography package yet, so this may settle its choice too.

| Noise package | Why not |
| --- | --- |
| `noise_protocol` 0.1.1 | From 2020; its README says it fails its acceptance tests |
| `noise_protocol_framework` 1.2.0 | Lacks the pattern we need; almost no tests |
| `tom_secure_link` 0.2.1 | Its own variant of Noise, with no published test vectors |
| `dart_libp2p` 4.12.2 | Lacks the pattern we need; brings a whole network stack |

Our code must pass the published Noise test vectors, and complete a handshake
with an established implementation in another language, before anything uses it.
The tests check the vectors from two implementations, cacophony and snow.
`make interop` runs live handshakes against snow, which is written in Rust, with
`tool/noise_interop.dart`.

### 4. The caller must already know the other peer's key

Noise offers several patterns. They differ in who reveals themselves first:

| Pattern | What a stranger can learn |
| --- | --- |
| `XX`: neither knows the other | Connecting is enough to be told the peer's key |
| `XK`: caller knows the key, and answers last | Nothing, but a removed member can confirm who is at an address |
| **`IK`: caller knows the key, and identifies itself at once** | Nothing, and neither can a removed member |

We use `IK`, in full `Noise_IK_25519_ChaChaPoly_SHA256`:

1. The caller sends its own key, encrypted so only the intended peer can read
   it.
2. The peer decrypts it and asks the app about that key. If it is welcome, the
   peer answers. Otherwise it closes the connection without a word.

The membership list already gives every member the others' keys. Wrong engram,
removed member, unknown caller and random bytes all get the same silence.

Both ends mix the protocol version and ensemble ID into the handshake. They are
never sent, but if they differ, the handshake fails. What is mixed in is a fixed
label, the version as one byte, then the ID with its length. 06 doesn't fix the
ID's format yet, so the app supplies it as 1 to 64 opaque bytes.

**What remains:**

- If a peer's private key is stolen, recordings of old calls *to* it reveal who
  called. They don't reveal what was said.
- A recorded first message can be replayed, and the peer will answer it. The
  replayer can't read the answer or continue. So a first message never carries
  data, and a caller counts as connected only after its next message arrives.
  That message is fixed too: an empty one, which is 16 bytes once encrypted.
- Response time may hint at why a call was refused.
- An observer sees that two addresses talk, when, and how much.

### 5. Knock for several members at once

A discovered address doesn't say *which* member it is, or of which engram, and
`IK` needs one key. So a caller sends 8 first messages together, each for a
different member, of any of its engrams. The peer answers one it can read.

- There are always 8, so the number doesn't reveal the size of the ensemble.
  An unused place starts with a newly made public key, then random bytes. A
  real public key never sets the top bit of its last byte, so purely random
  filler would give the count away. The places are in random order.
- The answer doesn't say which place it is for. The caller tries it against
  each member it knocked for.
- The peer tries every place with every one of its engrams, even after a
  match, so the time it takes doesn't say which matched.
- Each is an independent, unmodified Noise handshake, with its engram's own
  keys and prologue, so one knock can mix engrams.
- If the peer can read several, it asks the app about each in turn and answers
  the first whose caller isn't a stranger. So a caller removed from one engram
  still reaches another.
- More than 8 members, counted across the engrams, need more than one call.
- A peer in two of the caller's engrams learns that the caller's two keys are
  on one device, which the shared address already suggests. Nobody else does.
- All sizes are fixed: 96 bytes for each first message and 48 for the answer. A
  stranger never gets to state a length.

Mixing matters because a knock no one can read counts as a failed call
(decision 9). With one engram per knock, a neighbour with 12 engrams, sharing
one with us, would fail 11 times each time it found us.

### 6. One connection for each engram

Peers belong to one engram and have their own keys, so a connection does too.
Two devices that share three engrams open three connections. Combining them
would need a device-wide identity that links a person's engrams.

Both devices discover each other, so both may call, often at the same moment.
Anytype's two devices did so twice in 14 minutes.

The first version let each end decide alone, keeping the connection whose caller
had the lower key until one had carried a sync message. Building it showed that
the two ends see the connections arrive in different orders, so each can keep a
different one, and then the engram has none. So one end decides:

- **The peer with the lower key chooses.** Keys are compared byte by byte,
  first byte first, each read as unsigned. It keeps the first connection proved
  at its end and sends "ready" on it at once. It closes any later one between
  the same two peers without a word.
- **The other peer waits for "ready"** before sending anything but pings, and
  for no longer than 10 seconds. It never closes a connection for being a
  duplicate, so the two ends can't keep different ones.
- **A ready connection stays.** A new call between the same two peers never
  replaces it. In any-sync it does, so anyone holding a stolen key can push the
  real peer off. Here, a stolen key can't displace a working connection at all.
- **Nothing depends on timing.** A call still on its way can't make the two
  ends disagree, however the messages cross.

"Lower" is only a tie-breaker that both ends work out alone. After the
handshake each knows both public keys, and puts them in order the way a
dictionary orders words, with each byte a number from 0 to 255 in place of a
letter. A key starting `7f ff …` is lower than one starting `80 00 …`. Keys are
random, so being lower carries no rank or trust, and a device has a different
key in each engram, so it may choose in one and wait in another.

A knock is answered for one engram only. A caller that shares more engrams
with that device knocks again for the rest, leaving out the ones now connected.
The answering side also skips an engram already connected to that caller, as
it skips a stranger. Otherwise a knock that crosses a fresh connection, made the
other way a moment before, would be answered for that engram, closed as a
duplicate, and the engrams still missing would wait for the next round. If
every engram in the knock is connected, it answers one anyway, and that
connection closes as a duplicate once proved. An honest caller whose targets
were all connected from the other end meanwhile mustn't count as a failure.

A peer never calls its own key, and refuses a call from it. It can reach itself
through its own announcement, or a route that loops back.

### 7. Separate keys for signing and connecting

A peer's signing key (Ed25519) proves it wrote a record. Its connection key
(X25519) proves it is on the line. Using one key for both is possible but
fragile, and N98 asks for separate ones.

So a membership record needs **both public keys**. Protocol draft 06
lists both. Encrypting the engram's key to a member may need a third, which
belongs to the encryption design (#66).

Joining has the same gap. The keepers exchange key *fingerprints*, but calling
needs the key itself. An X25519 key is 32 bytes, as short as a typical
fingerprint, so the QR code can simply hold it. It must be the key of the peer
the joiner will call, which may be a blind peer rather than the one that sent
the invitation. That peer recognizes the joiner by its connection key, so the
invitation holds that key.

A connection key can't simply be replaced. The record holding a new one arrives
by syncing that engram, which needs a connection, and the other peers still
hold only the old key. An engram with two members would be cut off for good.
How a connection key changes is open (N120).

### 8. The app decides who is welcome

```dart
/// What the app says about a key that has proved itself.
enum Standing { member, invited, stranger }

abstract interface class ConnectionPolicy {
  Future<Standing> standingOf(EnsembleId ensemble, ConnectionKey key);
}
```

- `invited` is for someone who may only accept an invitation. The connection
  reports it, and the sync layer must limit what is sent.
- When the app removes a member, it tells this layer, which closes that member's
  connections at once.
- A forged discovery goodbye never closes a connection.

### 9. Limit everything

These are starting values, private to each device, so they can change freely.

| Limit | Starting value |
| --- | --- |
| Incoming connections not yet proved | 16, and 4 from one address |
| Handshakes being computed | 1 at a time |
| Time to finish a handshake | 10 seconds |
| Time a caller has for each of its messages, the knock and then the proof | 3 seconds |
| Failed calls from one address | 30 a minute, then refused unread |
| Outgoing calls in progress | 4 |
| Wait before calling a failed address again | 30 seconds, doubling to 1 hour |
| Members remembered as not at an address | 4,096, each for 1 hour |
| Failed knocks at one address | 15 a minute, then the round pauses |
| Wait before trying again for an engram that lost its place | 5 minutes, plus up to 30 seconds |
| Members in one knock | 8, from any of the caller's engrams |
| Addresses remembered for each limit kept per address | 256, the oldest dropped first |
| Proved connections | 32 |
| Silence before a proved connection is dropped | 90 seconds, with a ping every 30 |
| Time without a sync message before a connection gives up its place | 5 minutes |
| Messages waiting to leave on one connection | 4, then the app's send is refused |
| Questions the app hasn't answered yet, those given up included | 16 while answering knocks, 16 for proved calls |
| Time the app has to say whether a proved call may stay | 10 seconds |
| Rounds of calls in progress | twice the addresses remembered |
| Calls waiting for a turn to start | twice the addresses remembered, then refused |
| Time the app has to give the next member when listing them | 10 seconds, then the list counts as ended |
| Lists of members still being cancelled | 16, then no more are started |
| Time the app has to confirm a member after membership changes | 10 seconds, then the connection closes |

The largest message on the wire is part of the protocol instead: 65,535 bytes,
the Noise maximum, after a 2-byte length. Larger things are sent in pieces. A
receiver that falls behind stops reading, so data never piles up in memory.

Each message starts with a byte for its type, which is part of the protocol
too: 0 for a ping, 1 for "ready", 2 for a sync message. A ping and "ready" carry
nothing else, so the app's largest message is 65,518 bytes: the Noise maximum
less its 16-byte tag and the type byte. Anything else ends
the connection: an unknown type, "ready" from the higher key or sent twice, or a
sync message before "ready".

A connection sends a ping whenever it has sent nothing for 30 seconds, and is
dropped once it has heard nothing for 90. The silence clock doesn't run while
the app is slow to take a message. The fault is then this end's, and the other
peer is held up by TCP instead.

**Order matters.** A caller first gets one of the 16 places, and its 10 seconds
start then. Only after that does it wait for the one handshake being computed.
Syncthing computes its handshakes one at a time inside the loop that accepts
connections, so one slow caller holds up every other.

Only the computing takes turns. Reading the knock and waiting for the proof
don't, so a caller that sends nothing holds up nobody. If the app never answers
about a caller, the turn passes on when that caller's 10 seconds end. The work
given up stops at its next step, but the app's own work can't be stopped, so
while 16 questions are still unanswered, knocks are refused rather than add to
them.

**A caller has 3 seconds for each of its messages.** It makes its knock
before it connects, since that takes a slow device a while with 8 members in
it, and sends it at once; its proof follows as soon as the answer comes.
Holding places is the attack: without this, an address keeps its 4 places by
calling and saying nothing, and at one failure every 10 seconds a place, it
makes 24 a minute, never refused, so 4 addresses hold all 16 for good. At 3
seconds, an address that does so makes 30 failures in about 22 seconds and is
refused for the rest of its minute. Counting a silent call as several failures
doesn't work: the caller hangs up just before its time is up, and the call
fails like any other.

**A proved call holds no place while the app is asked again** whether it may
stay. So that wait has its own limits: 10 seconds, and 16 at a time. A call
that runs out of time is closed. A call is refused too if, while the app
answers, its network changes, its device is lost, or the app says membership
in its ensemble changed, since the answer may then be out of date.

**What has stopped holding stops at once.** A round of calls ends as soon as
the device it calls is lost, forgotten or replaced, or the network changes.
Its waits for a turn end with it, and a call it has under way closes its line
and records nothing. Rounds still ending count towards a limit of twice the
addresses remembered; a device kept waiting by it gets its round when one ends.
None waits long, since the app has 10 seconds to give each member it lists,
and a round doesn't wait for the app to finish cancelling a list. A round kept
from a turn because too many calls already wait gets its round once one
starts. A round paused for the knock budget is forgotten with its device, and
resumes if the budget forgets its address first.

**When membership changes,** every connection in the ensemble is checked, 16
at a time, the most questions the app is asked at once. One the app doesn't
confirm within 10 seconds is closed, and so is one still waiting its turn after
10 seconds, so an app that stopped answering doesn't keep a removed member
connected.

**Errors from the app** end the call they came up in, and are handed back to
the app rather than thrown where nothing listens.

**A connection holds at most 4 messages waiting to leave,** plus one ping. A
peer that stops reading then makes the app's sends fail, rather than pile up.

Calls refused unread, because a limit is full, don't count as failures. Every
other call that ends unproved does: a stranger, random bytes, a hang-up or a
caller that runs out of time.

Honest calls fail too, since a caller can't tell which of its engrams a device
holds. A round of calls to one address needs one knock for every 8 members,
counted across the caller's engrams, and all but the answered ones fail. The
wait before calling again applies to the whole round. A device with 12 engrams
of 3 other members each needs 5 knocks; one with 12 engrams of 8 needs 12, or
24 a minute at the first wait of 30 seconds. So the limit is 30. At 30 a
minute, refusing an address with five engrams costs a Pi 4 about 2.4 seconds a
minute, or 4% of one core.

**A limit only counts once something enforces it.** any-sync configures a rate
limit that none of its servers ever turns on. Each limit here gets a test that
would fail without it.

Three limits are kept for each address: places, failed calls and the wait
before calling again. Each table remembers at most 256 addresses. Dropping the
oldest lets an attacker with many addresses start afresh, but such an attacker
gets past limits per address anyway, and the 16 places still hold.

**What remains:** an attacker with many addresses can fill the 16 places and
keep real peers out while it continues. Connections already proved are safe.

**The 32 places take turns.** Each engram needs its own connection, so two
devices that keep everything, such as a laptop and a phone with 40 engrams,
can't connect them all at once. Pings mean a live connection is never silent,
so without a rule the first 32 would keep their places for good and 8 engrams
would never sync. So when all 32 are taken and a new connection is ready to
start, the one that has gone longest without a sync message gives up its place,
if that is over 5 minutes. Pings don't count as sync messages. Otherwise the
new one is refused, and its caller tries again on its next round. Each device
applies this to its own places.

The 32 are places for a peer and ensemble, not connections. Two connections
between the same two peers share one place while the duplicate is settled, so
settling never needs a free place, even on a full device. An honest peer needs
one each way at most, so a pair may have no more than two. Giving up a place
closes every connection that shares it. A place whose connection isn't ready
yet counts toward the 32, but can't be made to give up its place.

A change in an engram without a place waits for its turn: with 40 engrams
between two devices, at most a few rounds. What remains: if more than 32 engrams
sync without pause, the rest wait until one goes quiet.

**Calling out, in rounds.** A round is every knock to one address needed to
try each member not yet connected, 8 at a time. It knocks again after each
answer, since that device may hold more of our engrams. At most 4 calls are in
progress at once, across all addresses.

**The higher key makes one call of its own at a time to a member.** A device
can be announced at more than one address, such as its network's and a
container bridge's. Calling it at both at once made each end hold two calls of
its own, all a pair may have, and refuse the one the other end kept: no
connection at all, until the retry 5 minutes later. So where the other peer
has the lower key, and chooses, a member already being called is left out of
other knocks until that call ends, and is then tried at the next address. The
lower key may call at every address, since it closes the extra connections
itself. This depends only on this device's own calls, not on names, which
anyone can copy.

- **A round fails only if nothing is answered:** no TCP connection, or every
  knock failed. A round where some knocks fail and others are answered is the
  usual result with a neighbour that shares only some engrams, and isn't a
  failure.
- **Misses are remembered.** For each address and port, the members whose
  knocks failed there are left out of its next rounds. The port matters
  because two devices can share an address. Misses are forgotten after an
  hour, when that address is tried again, or at once when a different device is
  announced there under a new name. At most 4,096 are kept, the oldest dropped
  first. A newly added member is never one of them.
- **Rounds to one address start at most once in 30 seconds,** counted from the
  last, whatever starts them. So forged announcements can't start more, nor
  put off a real round.
- **The wait before calling again** follows a failed round: 30 seconds,
  doubling to an hour, kept for each address, not each port. A successful
  round clears it, and so does a different device announced there, though the
  30 seconds since the last round still apply. A round that only misses while
  this device has a connection at that address doesn't count as failed: the
  device there is answering, just not for those members, and counting it would
  make the hourly retries for them hold back everything else. A newly added
  member clears nothing: its device discovers this one and calls it.
- **A change of network, or waking from sleep,** clears every wait and every
  miss, since the same address may now be a different device. The app says
  when, since discovery restarts by itself. Every device discovery found is
  called again at once: discovery reports a device only when it first sees
  it, so one it still sees is never reported again, and after both ends wake
  neither would call. One no longer there fails its round like any other.
- **A caller keeps well under the other side's limit.** It lets at most 15
  knocks fail at one address in a minute, half the 30 an answering side
  allows. Then the round pauses until the minute is over, and doesn't count as
  failed. A knock refused unread looks like a miss, so tripping an honest
  peer's limit would hide its members for an hour.
- **A full device doesn't call** while none of its places is idle. The members
  it would have called are tried again after 5 minutes.
- **A round starts** when discovery finds a device or a different one is
  announced, and when the app has something to send in an engram that isn't
  connected. An engram that loses its connection, or is refused because the
  other device is full, is tried again after 5 minutes and up to 30 seconds
  more at random. Every address is tried again each hour, for the members that
  aren't connected or remembered misses. Closing a connection on purpose, for a
  removed member or on shutting down, starts nothing.
- **The app lists the members.** It answers which keys belong to an engram as a
  stream, read a few at a time, so the list is never held whole.

The 5 minutes match the idle time: a place can't be taken from a connection
that has carried a sync message more recently. The random extra makes two
devices less likely to call each other at once. Two devices that share 40
engrams have 8 waiting at a time, so every engram gets a turn within about 25
minutes, and at once when there's something to send. That costs about 8
handshakes every 5 minutes, under 2% of one core on a Pi 4.

### 10. Known addresses

A hosted peer is called at an address the app supplies, which may be public.
The app says where each address came from:

- **Entered by a person:** any address is allowed.
- **Learned from anywhere else:** a hosted peer refuses private and loopback
  addresses, so nobody can aim it at its data center's internal services. That
  covers other peers, and any relay or lookup service added later. Syncthing
  calls whatever address its relay names.
- **Names are looked up first, then checked.** A host name passes the rule only
  if the address it gives does. Syncthing's discovery server lets names through
  unchecked.
- **Nothing from discovery is ever looked up.** Discovery uses the address a
  packet came from, never one it claims, so a stranger's packet can't make a
  peer send a DNS query.

**Public means on the internet at large.** A learned address is refused if it
is private, loopback, link-local (where cloud servers answer questions about
themselves, at `169.254.169.254`), shared (CGNAT, which Tailscale uses),
unique-local, unspecified, multicast or broadcast, or in a range kept for
documentation, testing or future use. In IPv6 only `2000::/3` passes. An IPv4
address carried inside IPv6 (mapped, NAT64, 6to4, Teredo) is refused rather
than unwrapped, since what it reaches depends on the network.

**A known address is called like a device discovery finds,** for every engram,
with the same misses, waits and budget. It stays until the app removes it: a
change of network clears its misses and waits, as for any address, but not
the address, and forged announcements can't push it out.

- **A name is looked up before each round,** whatever starts it, at most once
  in 30 seconds, and again at once after a change of network. So a server
  that moves is followed when its connection drops. Only the addresses that
  passed the check are dialled, never the name, so a second answer can't swap
  in an inside one. A name that can't be looked up, or gives nothing allowed,
  is tried again after a wait that doubles from 30 seconds to an hour.
- **Limits.** At most 64 known addresses. Past that, the oldest learned one
  gives way; a learned address never pushes out one a person entered, and is
  refused if a person entered them all. A name is called at 4 of its
  addresses, IPv4 and IPv6 in turn, so a device listening on only one is
  still tried. At most 4 lookups run at once, each given 10 seconds. One that
  runs out of time still counts until it ends, since the system can't be made
  to stop it.
- **An address given that won't be called,** such as a learned private one on
  a hosted peer, is refused at once, so the app can say so. A host or port
  that can't be one is the app's mistake, and an error.
- **A hosted peer with discovery** still calls the devices discovery finds,
  which are on its own network by nature. It usually has none.

It runs over plain TCP. Networks that only allow web traffic will need something
more, such as WebSockets, which can carry the same Noise messages later.

The listener takes its port as a parameter. By default the system chooses a
free one, which N117 asks for. A hosted peer needs one that stays the same, so
whoever announces the port decides.

## Speed

Measured on 2026-12-20 with `cryptography` 2.9.0, compiled, on one core. Each
figure is the median of five runs. The Pi was idle; the desktop was busy with
other work, so its figures are rough.

| Operation | Raspberry Pi 4 | Desktop (Ryzen 9950X3D) |
| --- | --- | --- |
| One key exchange (X25519) | 2.06 ms | about 0.34 ms |
| Checking a signature (Ed25519) | 8.06 ms | about 1.3 ms |
| ChaCha20-Poly1305 | 7.35 MB/s | about 66 MB/s |
| AES-256-GCM | 3.96 MB/s | about 23 MB/s |

The test used 9 MB of memory on the Pi.

- **ChaCha20-Poly1305 is the right cipher.** It is nearly twice as fast as AES
  on the Pi 4.
- **Refusing a stranger** costs 8 key exchanges for each engram: about 16 ms on
  a Pi 4, or 80 ms with five engrams. A dozen such calls a second would keep one
  core busy, so decision 9 limits failed calls from each address to 30 a
  minute, and lets only one be computed at a time.
- **Connecting every engram shared with one device** takes a knock each, and
  each knock costs 8 key exchanges for each of the answering side's engrams.
  With 40 engrams, that's about 0.65 seconds a knock on a Pi 4, or 26 seconds
  for all 40. Slow, but within the limits.
- **Big files are slow but usable.** Encrypting 100 MB for the connection takes
  a Pi 4 about 14 seconds. A faster library could replace this one later without
  changing what is sent.

**A Pi Zero 2 W is not measured.** An emulated one took 3.02 ms for a key
exchange and managed 1.79 MB/s with ChaCha20-Poly1305 and 2.84 MB/s with AES. It
ranks the ciphers the other way round from the Pi 4, which suggests these show
the cost of emulation rather than the speed of the real device.

## How we will know it works

- The published Noise test vectors, and a handshake with another implementation
- Every refusal looks the same on the wire: wrong engram, removed member,
  stranger, random bytes
- A replayed, reordered or altered message ends the connection
- A test for each limit, including a caller that connects and says nothing
- A removed member's open connection closes
- A call to or from a peer's own key is refused
- A knock that mixes engrams is answered for one the caller belongs to, even if
  it was removed from another
- Sixteen silent callers can't stop a seventeenth from another address once a
  place frees up
- A second connection between the same two peers doesn't close the first once
  it is ready, even from someone holding a stolen key
- Two peers that call each other at the same moment keep the same connection,
  close the other without a sync on it, and don't call again in a loop (N119),
  whichever order their messages cross in
- Each table kept per address stops at 256 addresses
- Two devices that share more than 32 engrams sync every one of them, in turn,
  each within about 25 minutes
- A round to a neighbour that shares some engrams doesn't wait before calling
  again, and doesn't knock again for members that weren't there
- No more than 4 calls are in progress at once, and the misses stop at 4,096
- A knock that crosses a fresh connection is answered for an engram still
  missing
- The demo connects two devices by hand, including a phone
- A hosted peer never dials a learned address that isn't public, even when a
  name it looked up once gave a public one
- Known addresses outlast a change of network and forged announcements

## Settled in review

1. **`IK` is the handshake.** Strangers and removed members learn nothing. In
   exchange, a stolen private key exposes who called that peer in the past.
2. **Signing and connection keys are separate.** The membership record in 06
   has a field for each.
3. **Each engram gets its own connection.** An observer may guess how many
   engrams two devices share, but nothing links a person's engrams.
4. **Quantum-resistant key exchange waits.** Someone recording traffic today
   might decrypt it decades from now. Standard Noise has no settled answer yet,
   and the version number lets us add one later.
