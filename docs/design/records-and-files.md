# Exchanging records and files

- **Status:** agreed on 2026-12-28. The record format is built (2026-12-30);
  the rest is not yet
- **Answers for the threat model:** T25, T31 and T32, and part of T38, in
  brainframe's `docs/p2p-sync/`
- **Leaves open:** N89 (key rotations), N90 (membership changes), N92 (removal
  sets) and N94 (snapshots), which nothing here may build on

## What it does

A connection carries messages between two members of an engram. This layer
turns those messages into edit records and files: it works out what each side
is missing, sends it, checks what arrives, and tells the app what it thinks of
each one. The app stores and merges; this layer never touches storage.

The goal of the first version is a demo: two clients exchange made-up edit
records and files over a real connection. It uses a membership list and an
engram key given by hand, so it needs none of the questions left open above,
and it never carries anyone's real notes.

## Measured: how big an edit record gets

Measured on 2026-12-28 with `crdt_lf` 3.5.0 on a desktop, by
`tool/measure_records.dart`, which can be run again whenever `crdt_lf`
changes. Each note is at BrainFrame's limit of 128 KiB of UTF-8 text. A change
is one `crdt_lf` change, encoded with `Change.toBytes`; a snapshot is
`takeSnapshot().toBytes()`. Memory is the most the compiled process used,
including the encoded changes held to measure them; with nothing in it, the
process takes 7 MiB.

| The note | Changes | Largest change | All changes | Snapshot | Memory |
| --- | --- | --- | --- | --- | --- |
| One insert, ASCII | 1 | 2,867,134 B | 2,867,134 B | 2,998,268 B | 154 MiB |
| One insert, accented (2 bytes each) | 1 | 1,490,877 B | 1,490,877 B | 1,556,475 B | 96 MiB |
| One insert, CJK (3 bytes each) | 1 | 1,032,109 B | 1,032,109 B | 1,075,861 B | 80 MiB |
| One insert, emoji (4 bytes each) | 1 | 1,556,413 B | 1,556,413 B | 1,622,011 B | 92 MiB |
| Typed a letter at a time, in order | 131,072 | 122 B | 15,957,717 B | 2,998,268 B | 374 MiB |
| Typed a letter at a time, anywhere | 131,072 | 141 B | 18,361,129 B | 2,998,268 B | 380 MiB |
| Filled, emptied, filled again | 3 | 2,883,687 B | 8,355,833 B | 3,014,780 B | 254 MiB |
| The same, emptied and refilled in one transaction | 3 | 2,883,687 B | 8,355,833 B | 3,014,780 B | 251 MiB |
| Filled and emptied 12 times, then filled | 25 | 2,883,689 B | 68,913,176 B | 3,014,780 B | 1,341 MiB |

- **About 22 bytes for each character.** Each character gets its own element,
  with its own ID. ASCII is the worst case, since it has the most characters
  for its bytes.
- **One change can be nearly the whole snapshot.** BrainFrame brings an
  existing note in as a single insert of its whole text, so one edit record
  can hold about 2.9 MB. Emptying the note is a change of about 2.6 MB.
- **The largest found is 2,883,689 bytes, but the worst case isn't known.** A
  transaction doesn't merge a delete and an insert into one change, and
  counters in the millions add only 2 bytes. Other shapes, such as several
  writers, or a later `crdt_lf`, could be larger.
- **A note's history can be far larger than the note.** Typed a letter at a
  time, one 128 KiB note has 16 MB of changes; emptied and refilled a dozen
  times, 69 MB. How a new member catches up has to allow for that.
- **Memory, for BrainFrame to know:** one such note took between 80 MiB and
  1.3 GiB here. BrainFrame's budget on the smallest Pi is 448 MB. This package
  only carries the bytes, so it doesn't act on this.

So an edit record can need well over 44 connection messages.

## Decisions

Each was agreed in turn on 2026-12-28.

### 1. Where the size caps live

Every member of an engram must refuse the same records, or the history
splits: 06 says so for files, and the low-resource rule for records.

**Decided on 2026-12-28: the record cap comes from the note limit.** Each
engram has a note limit, in bytes of UTF-8, and a file cap, both fixed when it
is made, and the app gives both for each engram, as it gives the members. Set
on its own, a record cap below what a full note produces would leave a note
that can never sync, so the record cap is worked out from the note limit by a
rule every member applies:

> record cap = note limit × bytes per character + room for the header

- **Bytes per character is 24,** part of the wire format version, since it
  follows from how `crdt_lf` encodes a change. The largest measured is 22.0
  (2,883,689 bytes for 131,072 characters); 24 leaves room for a worst case
  not yet found. At BrainFrame's 128 KiB, the body may be 3 MiB.
- **Room for the header** is 8 KiB (question 2).
- **The package keeps a ceiling** on the note limit it accepts, 128 KiB for
  now, so that a hostile engram setting can't make a Pi hold more.
- **Changing a limit later waits,** since every member must agree on it
  (close to N90).

### 2. The record format

06 fixes some of it: every edit is signed, links by hash to the edits it
builds on, names the key it was encrypted with, and holds one `crdt_lf`
change. The header can be read by every member; the body is encrypted.

**Decided on 2026-12-28: the header.** Every member can read it; the body
is sealed with XChaCha20-Poly1305 under the engram key.

| Field | Size | Why |
| --- | --- | --- |
| Format version, record type | 2 B | Edit records now, other kinds later |
| Engram | up to 65 B | As connections name it |
| Document | 16 B | The note's ULID, BrainFrame's `crdt_lf` document ID |
| Edit ID | 24 B | `crdt_lf`'s operation ID: the writer's peer ID and clock |
| Dependencies | up to 128 × 56 B | Each an edit ID and the SHA-256 of that record: 06's signed, hashed link back |
| Key ID | 16 B | Which engram key sealed the body, as 06 requires |
| Nonce | 24 B | Random for each record, for XChaCha20-Poly1305 |
| Body length and hash | 36 B | Checked against the cap first; lets a blind peer check the body |
| Signature | 64 B | Ed25519, by the peer in the edit ID, so nobody signs another's edits |

- **At most 128 dependencies.** A change depends on the note's heads, the
  latest edits not yet merged. More than 128 would need that many writers
  editing one note at once with no edit between to merge them; such a change
  can't become a record, and the app is told so.
- **The engram and the note are signed.** A `crdt_lf` change names neither,
  so it is the signed header that ties a record to them: the engram must be
  the connection's, and the app stores the change under the header's note, so
  a record can't be replayed into another engram or note (T32).
- **A random nonce for each record.** Every member seals with the same engram
  key, and a nonce used twice under one key breaks ChaCha20-Poly1305. The edit
  ID can't serve, since a conflicting record reuses it. A random 24-byte nonce
  needs no coordination, which is what XChaCha20 is for.
- **Room for the header is 8 KiB.** The largest header is about 7.4 KB, so
  question 1's rule gives a record cap of note limit × 24 + 8 KiB.

After decrypting, the edit ID and dependencies in the body must match the
header. Lengths are checked before anything is read into memory, and the
envelope is parsed by code small enough to test against every malformed input
(06's "crafted malicious payloads").

Also decided:

- **Decided on 2026-12-28: the wire format pins `crdt_lf`'s change schema.**
  Version 0 says the body is a `crdt_lf` change in schema 2, checked before
  anything else, and a test fails as soon as an upgrade changes the schema. A
  record in a schema this device doesn't know is kept and reported as
  unreadable, not rejected, so a newer device's edits are neither lost nor
  stopped from passing on. A new schema needs a new wire format version.
- **Decided on 2026-12-28: the body is sealed in one piece.** Its header must
  be checked against the decrypted change anyway, so the whole body is needed
  before a verdict either way. Memory is bounded by the budget in question 8.
  Only proved members can send, so a stranger can't make a device collect
  anything, and a blind peer checks the signature and a hash of the body as
  the bytes arrive, without holding the record.

**Settled while building it, on 2026-12-30.** The code is in
`lib/src/records/`.

- **A header format this device doesn't know is rejected, not kept.** Even
  its layout is unknown, so neither its signature nor its size can be
  checked, and nothing unchecked is stored. An unknown `crdt_lf` schema is
  different: it is found inside a body whose signature and seal have already
  checked, so that record is quarantined.
- **An edit ID is unique only within a note.** BrainFrame writes every note
  under one peer ID, and each note keeps its own clock, so two notes edited
  in the same millisecond share an edit ID. A record is known by its note and
  edit ID, and the app is asked what it holds in the record's own note.
- **A dependency held under another hash is conflicting,** with the
  dependency named. Like two records with one edit ID, it shows that two
  versions of an edit exist.
- **The cap counts the sealed body, tag included.** The body cap is the
  note limit × 24; the record cap adds the 8 KiB of header room.
- **A record's hash is the SHA-256 of its signed header,** every byte before
  the signature. It is what dependents name and what decides a duplicate. It
  covers the body through the body's hash, and doesn't depend on how a
  signature library treats signatures that can be rewritten. Sealing a change
  twice makes two records, with two nonces and two hashes, which a receiver
  holding the first reports as conflicting. So, as agreed, a writer seals
  each change once and keeps the record, and the app sends those bytes
  again.
- **Version 255 is reserved.** The version byte is the one part of a
  record fixed forever: a device reads it first and rejects a version it
  doesn't know, so every byte after it may change in a later format. To keep
  a way past 254 versions, 255 will never be a version itself; it is kept to
  mean that a longer version number follows. Until such a format exists, a
  record starting with 255 is rejected like any other unknown version.
- **A header has one valid form.** Its dependencies are in order of edit ID,
  byte by byte, none named twice and none the edit itself; the body is at
  least its 16-byte tag; nothing follows the body. Two peers that accept a
  record agree on every byte of it.
- **The signature covers a context string first,**
  `brainframe-sync edit record, format 0` and a zero byte, so a signature
  made for anything else can't pass for an edit record.
- **The body's associated data is the header through the nonce,** so a body
  can't be moved under another header. The body's length and hash come after
  it and are covered by the signature.
- **The signer's standing is told only after the signature checks.**
  Anyone can name a removed member in a header; until the signature checks,
  the record is just a forgery.
- **The package reads the change's IDs itself** before handing the body to
  `crdt_lf`: the schema byte, at most 128 dependencies, and every length
  checked. `crdt_lf`'s reader multiplies a count it hasn't bounded.
- **Measured on golem,** a full-size record of 3 MiB takes about 0.4 s to
  seal and 0.33 s to check, with a peak of 15 to 17 MiB above the start:
  some five copies of the record while it is opened. The 16 MiB budget in
  question 8 counts records held, so, as agreed, records over 1 MiB are
  checked one at a time across every connection, and smaller ones meanwhile.
  The worst case is about 16 MiB held and 17 MiB being checked.

### 3. Records larger than a message

A connection message holds at most 65,518 bytes, so a full record takes about
50 messages, and a large file thousands.

**Decided on 2026-12-28: a record and a file take turns.** Each direction of a
connection carries at most one record and one file at a time, and alternates
their messages, so a large file never holds up an edit. Each starts with its
declared length, checked against its cap before anything is kept, and is
counted as it arrives: one that runs over is refused at once.

**Decided on 2026-12-28: the receiver says "send it now".** A record is sent
only once the receiver grants it, after taking it from an offer and finding
room in its budget; a file's pieces, 4 ahead of what the receiver has. So a
receiver never waits by leaving the connection unread, which would hold up
pings and trip the 90 seconds of silence.

**Settled while building it, on 2026-12-30.** The code is in
`lib/src/records/record_session.dart` and `record_transport.dart`; question 4
will drive it.

- **Each side opens with hello,** as agreed: its record format version, and
  the engram's note limit and file cap. Any difference closes the
  connection, so two devices that would refuse each other's records never
  start, and the app hears why.
- **An offer entry carries the record's length,** as agreed: 60 bytes, the
  edit ID, the record's hash and 4 bytes of length. So a receiver knows
  what it reserves when it grants. Both sides share the engram's limits, so
  an offer of a record of no bytes, or larger than the engram allows, breaks
  the protocol.
- **One offer at a time in each direction.** An offer is answered once with
  the entries wanted, and ends with the last of their answers; then the next
  may follow. So at most 64 records are in play per direction.
- **Not wanted:** an edit the app holds under any hash, one named twice in
  the offer, one larger than this device could ever hold, or all of them if
  the app can't say what it holds in time.
- **One already on its way from another device is waited for,** for up to
  10 seconds, a record's stall time, and then asked about again: held by
  then, it isn't wanted. So a record two devices offer at once is usually
  sent once. Still on its way after 10 seconds, it is wanted anyway, since
  an offer isn't signed and the other may be made up: a member can then
  delay a record, but never keep it from arriving. While one offer waits,
  the entries no one else is bringing are claimed, and none given back, so
  two waiting offers can't keep waking each other.
- **Records of one edit are checked and saved one at a time across all
  connections.** Two versions arriving at once are then checked one after
  the other, and the second is seen as conflicting, not accepted twice.
- **Another version of an edit held is not fetched, but the app is told,**
  as agreed: which note, which edit, and both hashes. It is a warning, not
  proof, since an offer isn't signed; whether to fetch the signed header as
  proof, and how the app then holds two versions, is a protocol question
  for brainframe's review notes.
- **Records are checked and saved one at a time on a connection,** in the
  order they arrive. They come in dependency order, so each must be saved
  before the next is checked against it, or it would be reported pending.
  Up to 4 more may arrive meanwhile.
- **The sender reads each record from the app as it sends,** as agreed, a
  piece of at most 65,516 bytes at a time: a sync message holds 65,518. The
  whole record is never held on the sending side.
- **A record that stalls or arrives too slowly is dropped, and the
  connection stays up,** as agreed. The receiver answers it refused as
  stalled and frees its place; the sender stops sending it and won't offer
  it again on that connection, so a link too slow for one large record still
  carries the rest. Pieces of it already on the way carry its number, so
  they are thrown away, though never more than it had left.
- **Replies are capped at 32 waiting to be sent.** An honest exchange needs
  about a dozen; a peer that sends offers without reading the answers breaks
  the protocol.
- **A record being checked or saved stays counted** when its connection
  closes, until that finishes, so closing and calling again can't make a
  device hold more than its budget.
- **The budget is shared by every connection,** each peer counted by its
  connection key, so its two connections share one part. A record's length
  is reserved when it is granted and freed once it is answered, or when its
  connection closes.
- **Only members exchange records.** An invited peer's connection carries
  none, and a member who becomes invited is sent and given no more.
- **Every peer must share** the message types, 64 entries an offer and 4
  records unanswered; each device may choose its deadlines and how many
  refusals it remembers, 1,024 by default.

### 4. Working out what each side is missing

This is the largest question. An engram can have thousands of documents and
millions of changes, and neither side may hold the whole list.

**Decided on 2026-12-28: notes are compared in buckets, and nothing is
remembered about the other device,** close to how any-sync does it:

1. Each side sums up each note as a hash of its heads, and sorts the notes
   into 256 buckets by a hash of the note's ID. It sends one hash per bucket,
   over the summaries in it: 8 KB in all.
2. For each bucket that differs, the two exchange its notes' summaries, a few
   at a time.
3. Each note that differs then goes on to the edits themselves.

It works the same after a reinstall, a restored backup, or with a device never
met. Two engrams already in step cost one exchange of 8 KB. Making the bucket
hashes means reading every note's summary once per connection, a few at a
time. Syncthing instead remembers, for each device, how far through its
records it got: cheaper between devices that know each other, but it needs
state the app would store for each device, starts over after any reset, and
offers again records that both devices got through a third.

**Decided on 2026-12-28: for a note that differs, a version vector, then an
offer.** The receiver sends the note's version vector, the latest edit it has
from each writer, 24 bytes each. The sender's app lists the edits newer than
that, in dependency order, as `crdt_lf`'s own sync does. The sender offers
them as edit IDs and body hashes, 56 bytes each, a few at a time, and the
receiver answers with the ones it wants: only those are sent. So a record the
receiver refused, which doesn't move its version vector on, or one already
arriving from another device, costs 56 bytes rather than up to 3 MiB.

**Decided on 2026-12-28: when the heads still differ, walk back from them.**
A version vector can hide a gap. A device restored from an old backup makes a
new edit before syncing; whoever takes it now counts that writer as up to
date, and is never offered the lost edits another device still holds. The
two notes' heads then differ for good, though nothing is offered. So:

- **The vector counts accepted records only,** never pending or quarantined
  ones.
- **If the vector's offer brings nothing and the heads still differ,** each
  side sends its heads. Each head the other lacks is offered, with its
  dependencies, back to edits both have, 64 IDs at a time, so a long gap
  costs a few round trips and nothing large in memory.

**Settled while building it, on 2026-12-30:** the first half, buckets,
summaries and version vectors, is built; walking back from the heads is next,
once its order and bounds are settled.

- **Summaries count accepted records only,** as agreed, like the version
  vector. A note's summary is SHA-256 of a context string, then each head's
  edit ID and record hash, in order of edit ID. A note with no accepted edit
  isn't listed. So a quarantined or pending record held by both devices
  doesn't make the note differ. One that only one device accepted still does,
  on every connection, until both agree; each time costs a page of notes, a
  vector each way and one offer entry, never the record.
- **A note's bucket is the first byte of SHA-256 of a context string and its
  ID,** not the ID's own first byte: a ULID starts with the time, so new notes
  would crowd a few buckets. A bucket's hash is SHA-256 of a context string,
  then each note's ID and summary in order of ID; an empty bucket is 32 zero
  bytes.
- **Each side pulls what it is missing.** After hello, each sends its 256
  bucket hashes, 8 KiB. For each bucket that differs, each asks for the
  other's notes in it, 256 at a time in order of ID, and compares them a page
  at a time against its own. For each note it lacks or holds differently, it
  sends its version vector; the other side offers what is newer, 64 records
  an offer, then says it has caught up.
- **Offers take turns.** The app's own offers and those answering a vector
  share the one offer each direction carries, so each waits for those before
  it, at most 8 waiting; past that, an offer is refused at once.
- **One pull waits at a time in each direction,** so a first sync where all
  256 buckets differ queues one ask and one reply, never 256. A second pull
  before the first is answered breaks the protocol.
- **A version vector names at most 2,048 writers,** 48 KiB, as agreed.
  A device with more leaves out those it heard from longest ago; the other
  side offers their edits again, and turning each down costs an offer entry.
- **Each note gets one pass a connection.** A note that can't be brought in
  step, its records refused or quarantined, is asked about once and then left
  for the next connection, so catching up always ends.
- **The app is asked through a `NoteIndex`:** the notes in order of ID, a
  note's version vector, and the edits newer than a vector, in dependency
  order. Lists are streamed and read only as far as needed, each item within
  10 seconds. An app that fails or is too slow stops that side's pull, and its
  answer to the other side's ends early; the connection stays up.
- **Only members are told anything.** A side doesn't send its buckets to a
  peer not a member, and answers a pull from one, should its standing change,
  with an empty page or no offers.
- **`caughtUp` needs the other side's buckets.** A peer without a note
  index, or whose app failed to sum up its notes, never sends them; whether
  to add a message saying so is left for later, and until then catching up
  completes, incomplete, when the connection closes.
- **A hostile member can make a pull long, not large.** Each page must move
  on past the last, and every count is bounded, so it can cost time and
  bandwidth, never memory.

**Settled while building it, on 2026-12-31:** walking back from the heads.
This changes the wording of 2026-12-28, where each head was to be offered
with its dependencies: the side missing edits now drives the walk.

- **The puller walks, and checks what it has accepted itself.** After a
  note's vector is answered, it sums up its own heads again; only if they
  still differ from the other side's does it ask for the other side's heads.
  Each it hasn't accepted, it asks what that edit builds on, and so on back,
  until every edit named is one it has accepted. No message says "I hold
  this": the puller asks its own app.
- **It stops only at accepted edits,** not at every edit it holds. An edit
  held pending is waiting on something earlier, which is what the walk is
  looking for; stopping there would leave the gap for good, since the vector
  doesn't count pending edits either.
- **An edit accepted here under another hash is told to the app** as another
  version, and not fetched, as for an offer. The walk is the only way to see
  one the vector hides.
- **Records still come oldest first.** The puller sorts what it found by
  dependency itself, since it learned each edit's dependencies on the way,
  then asks the other side to offer them in that order, 64 at a time. An
  edit's clock isn't checked against its dependencies', so sorting by clock
  wouldn't be safe.
- **A walk holds at most 1,024 edits, and a note has at most 256 heads,** as
  agreed. Past either, the note is fetched whole: an empty vector, so every
  accepted edit is offered in dependency order, and those already held are
  turned down at 60 bytes each. A gap always heals, and a peer inventing an
  endless chain gets no further than 1,024.
- **An answer about dependencies follows on,** as agreed: after the edits
  asked about, it carries on down the dependencies they name, as far as one
  message holds, about 800 edits of a straight run. A gap of 1,024 edits
  takes about two round trips rather than 1,024. Each extra answer must be
  of a dependency named earlier in the same message, and none twice. If
  even the edits asked about don't all fit, since one with 128 dependencies
  is 7 KiB, it answers as many as fit and the rest are asked again.
- **The walk keeps only the edits it found missing,** at most 1,024, each
  with those of its dependencies also missing, so it holds tens of KiB
  rather than every dependency named.
- **A side ahead stops at the heads,** since it has accepted them all.
- **A side that refused a record walks back to it on every connection,** since
  it never accepts it: each time costs the heads, a reply or two about
  dependencies, and an offer of the record, refused again. The record itself
  is sent each time, as the vector already does; that cost is bounded by the
  engram's record cap, and remembering refusals is for later.
- **Each note gets one walk a connection,** like its vector.
- **The app is asked three things more:** a note's heads, what some edits
  build on, and how to offer some edits. Each counts accepted records only,
  and gets 10 seconds. Failing while answering, a side answers as if it held
  nothing; failing while walking, it stops its own pull.

### 5. Acknowledging only what is saved

A record is acknowledged only once the app confirms it is stored (CLAUDE.md).

**Decided on 2026-12-28:**

- **Every record sent gets one answer:** stored, with its verdict, or refused,
  with the reason. A refused record isn't offered again on that connection.
- **At most 4 records go unanswered** on a connection; the sender waits before
  the fifth. What a receiver holds for them counts toward the budget in
  question 8.
- **The app has 30 seconds to save each record,** longer than its 10 for other
  answers, since 3 MiB on a Pi's SD card can be slow. Past that, the record
  counts as not received.
- **Nothing is remembered between connections.** Records left unanswered when
  a connection drops are found again by the next one's version vector and
  offer, so the sender never stores what it sent.
- **A record whose dependencies haven't arrived** is reported as pending, and
  the app stores it, not the package. Since records are sent in dependency
  order, this happens mostly after an earlier one was refused.

### 6. Verdicts

CLAUDE.md lists them: accepted, quarantined, pending, duplicate, conflicting
and rejected, each with a reason.

**Decided on 2026-12-28,** checked in this order, cheapest first:

| Verdict | When | Who decides |
| --- | --- | --- |
| Rejected | In a header format this device doesn't know, malformed, over the cap, a bad signature, can't be decrypted, the header doesn't match the change, or the signer isn't a writer | The package, asking the app for the signer's key and standing |
| Quarantined | Sealed with a key this device doesn't have yet, or in a schema it doesn't know | The package; the app keeps it and asks for a check again later |
| Duplicate | The same edit ID and hash as one stored | The package, asking the app what it holds under the ID |
| Conflicting | The same edit ID with different content (06), or a dependency held under another hash | The package, from the same answer |
| Pending | A dependency isn't stored yet | The package, asking about each dependency's ID and hash |
| Accepted | Everything checks out | The package |

- **The app answers through interfaces it implements,** as it does for
  connections: a writer's signing key and standing, an engram key by its ID,
  and what it holds under an edit ID. Each question counts toward the limit
  on the app's unanswered questions, so a record's dependencies, up to 128,
  are asked about in one question rather than one each.
- **The signature is checked before anything is decrypted,** so a forged
  record costs one check, about 8 ms on a Pi 4.
- **Edits from a removed peer after its removal** are 06's quarantine case,
  which needs removal sets (N92). Until then the app's answer about standing
  covers it: a signer it calls removed is rejected.

### 7. Files

BrainFrame already records a file's version as a `crdt_lf` change: a register
holding the file's SHA-256 and size, never its bytes. So a file's edit record
is an ordinary edit record, and this is about moving the bytes.

**Decided on 2026-12-28:**

- **The app asks for the bytes.** Once a file's record is accepted, the app
  checks whether it has that file, and if not asks the package to fetch it
  from a device that has it.
- **On the wire, a file is named by a keyed hash:** a hash of its SHA-256,
  keyed with the engram key. The plain SHA-256 is only ever inside a record's
  encrypted body, so a blind peer that stores and passes files on can't check
  whether the engram holds a file it already knows.
- **The size comes first,** and the receiver refuses the file at once if it is
  over the engram's file cap or differs from the size in the record.
- **Sealed in pieces of up to 65,516 bytes with the STREAM construction,** as `age`
  does: the file starts with a random 16-byte salt, its own key is derived
  from the engram key and the salt with HKDF-SHA256, and each piece's nonce is
  its number and a flag marking the last. Nonces repeat across files but never
  under one key, and a file cut short, reordered or padded is caught.
  Each piece goes straight into a sink the app gives, so a file is never held
  whole.
- **The SHA-256 is checked at the end** against the record, and the verdict
  reported; the app decides what to keep.
- **A broken transfer picks up where it stopped:** the app says how many bytes
  it has, and the sender starts at the next piece.
- **The app re-reads what it has, on a resumed transfer** (agreed on
  2026-12-31). Before asking for the rest, it streams back the bytes it
  already holds, and the package hashes them as they pass, never holding
  them, so every file is checked the same way. The cost is reading the first
  part once more from storage.
- **Open: what a blind peer can check of a file.** It has neither the key nor
  the plain hash, so it can check neither a piece nor the whole, only the
  size. Blind peers aren't built yet.

**Settled while building the sealing, on 2026-12-31:**

- **Every peer cuts a file at the same places,** 65,500 bytes apart, and
  numbers its pieces from the file's start: the number is in the nonce, so a
  transfer picks up at a piece boundary from any sender, under its own new
  salt.
- **A sealer seals each piece once, in order,** keeping its own count, so
  no two pieces share a nonce; sending a piece again takes a new sealer and
  a new salt.
- **An empty file is one empty piece,** marked last, as in `age`.
- **Each use of the engram key gets a key of its own,** by HKDF-SHA256 with
  a label: one names files, by HMAC-SHA256 of their SHA-256; one per file
  seals its pieces, from the salt, and the file's name, so a piece of one
  file never opens as another's. Record bodies keep the engram key.
- **A piece's length is checked before it is opened:** the size comes first,
  so the receiver knows each piece's exact length and which is last.
- **Test vectors pin the name and sealed pieces of a one-piece and a
  two-piece file,** worked out apart from this package, in Python.

**Settled while building the transfer, on 2026-12-31:**

- **The ask names the key by its ID** (agreed): the sender looks up the
  file under that key's name, and seals it under that key. A sender without
  the key, the file, or the file at that size says it doesn't hold it. Key
  rotation stays out (N89), but needs no change to the wire.
- **A part held off a piece boundary goes back to the last boundary**
  (agreed): the app is told to keep only that much, and loses at most one
  piece. A part longer than the file can't be of it, and starts again. A
  file held whole is only checked, and nothing is asked.
- **The part held is hashed only once the sender says it holds the file,**
  so a device that lacks it costs nothing to ask.
- **A piece that doesn't open stops that file alone** (agreed): the
  receiver cancels it and keeps what was written, and the connection stays
  up for records and other files, as for a rejected record.
- **Every interruption keeps what was written:** a stall, a cancel, a
  failure on either side, the session ending. The app hears how much, to
  pick up from, there or from another device.
- **The receiver sets the pace:** the next piece is granted only once the
  one before is written, at most four ahead, so a slow disk slows the
  sender. Its stall clock runs only while a piece or the answer is owed: a
  slow disk isn't a stall.
- **A file arriving too slowly is stopped, as a record is** (agreed): after
  10 seconds and 1 more for each 16 KiB still to come, about 16 KiB a
  second, so a member can't hold one of the four places by sending slowly.
  That clock, too, runs only while a piece is owed, and what arrived is
  kept.
- **The sender has 5 seconds** to say whether it holds the file, both of
  its questions to the app together, and 5 to read each piece: less than
  the receiver's 10, so the receiver hears why a file stopped.
- **The pure-Dart SHA-256** hashes as the bytes pass. The default one may
  be swapped for a platform's that holds every byte until the end.
- **A member's hostile first part is caught only at the end:** what a
  receiver held already isn't sealed, so a bad part, from a hostile member
  or a broken disk, shows only in the final hash, as "differs".
- **One file is sent at a time on a connection,** and one ask may wait while
  a cancelled one unwinds; anything more breaks the protocol, so a member
  can't make the app open files faster than it reads them.
- **Pieces of files and records take turns** at the writer, after every
  other message: while both have a piece coming, the one whose turn it is
  goes next, so neither starves the other however quickly it reads. The
  cost: each waits on the other's read, up to 5 seconds for a file's piece,
  and up to the receiver's 10-second stall for a record's, whose read has no
  deadline of its own on the sender.
- **The app can't stop a file it asked for,** short of closing the
  connection; that is for later.
- **The rules every peer must follow are N130** in brainframe's review
  notes.
- **Unopened pieces are bounded** at four a file, four files arriving: about
  1 MiB in all.

### 8. Limits

**Decided on 2026-12-28.** Each gets a test that would fail without it.

| What | Limit | Why |
| --- | --- | --- |
| Records being received, checked or saved, across all connections | 16 MiB in all, and one full-size record per peer | About 5 full-size records, however many connections; no member can take it all |
| Records unanswered on a connection | 4 | Question 5 |
| Time for the app to save a record | 30 s | Question 5 |
| Note summaries in one message, comparing buckets | 256 | About 12 KB; the next page waits for the answer |
| Edit IDs in one offer | 64, one offer waiting at a time | About 3.8 KB, at 60 bytes an entry |
| Files arriving at once | 4 across all connections, one per peer, none from two | Each holds one of the app's sinks open, and up to 4 sealed pieces |
| Pieces of a file granted ahead | 4, each once the one before is written | The app's disk sets the pace |
| Files sent at once | 1 a connection, and one ask waiting after a cancel | A member can't open files faster than they are read |
| Time for the sender's app to answer or read a piece | 5 s | Less than the 10 s stall, so the receiver hears why |
| A file that arrives too slowly | Stopped after 10 s + 1 s for each 16 KiB to come, counted while a piece is owed | As for records; what arrived is kept |
| A file's piece | 65,500 bytes, 65,516 sealed | One sync message, less its type and number and STREAM's tag |
| A record or file that stops arriving | Dropped after 10 s with no piece | So a stalled one frees its place |
| A record that arrives too slowly | Dropped after 10 s + 1 s for each 16 KiB, about 3 minutes in full | A piece every 9 s would otherwise hold its place for minutes |

- **Members are slowed, never counted.** 06 worries about a compromised writer
  sending millions of small edits. Refusing records past a count would let one
  device accept what another refuses, the split the size rules prevent. A busy
  receiver grants records more slowly instead, so a flood costs time and
  refuses nothing. A cap on how many records an engram may hold has to be a protocol
  rule every member applies, so it goes to brainframe's review notes.
- **10 seconds is shorter than a connection's 90 seconds of silence,** since a
  stalled record holds memory and a silent connection almost none.

### 9. The demo

**Decided on 2026-12-28:** `example/sync.dart`, built on `connect.dart`.

- **Two pastes introduce the devices.** The first makes a new engram, with an
  ID, a key, and its own connection and signing keys, and prints them as one
  code. The second pastes it and prints its own two keys for the first. Passing
  the engram key so is fine only because the notes are made up; it stands in
  for joining (N90).
- **Commands:** `note <name> <text>` adds text to a made-up note, held only in
  memory; `fill <name>` fills one to 128 KiB, for a full-size record;
  `file <path>` sends a file; `show <name>` prints a note as this device has
  it.
- **Both print the verdict on each record and file** as it arrives. Files
  received go to the folder given with `--out`.
- **The caps are options,** `--note-limit` and `--file-cap`, so setting them
  differently on the two shows a record refused for its size.
- **It shows the edge cases:** edits on both sides while apart merge when they
  meet again, a file over the cap is refused before its first byte, and a
  transfer stopped with Ctrl+C picks up where it stopped.

**Settled while building it, on 2026-12-31:**

- **The caps travel in the code.** Only the first device takes `--note-limit`
  and `--file-cap`; its code carries them, so both have the same, as every
  peer of an engram must (N124). Given different caps, the receiver would
  close the connection on an offer over its own, and catch-up would offer it
  again on every reconnect. So a refusal for size shows at the sender: a note
  past the limit is refused before sealing, and a file over the cap before
  its first byte.
- **`--state <file>` keeps a device's keys and pairing,** never its notes. Run
  again with it, a device comes back as the same writer, refuses edits until
  it has caught up, and pulls its notes back from the other. A fetch it was
  making picks up from the last whole piece of the part file in `--out`.
- **A file reaches the other device through a note.** `file <path>` adds a
  line to the note called `files`: the file's SHA-256, size, sharer and name.
  The other device fetches each file listed there once that edit is merged,
  and again after each catch-up until it has it. The part file is named by
  the hash, never by the name the other device chose.
- **`offline` and `online`** close the network side and start it again, notes
  kept, so the two can edit apart on one machine.
- **The pasting device starts its network only once its reply is pasted,**
  when the person presses Enter. A call that fails waits 30 seconds or more
  before the next, so calling before the first device is listening would
  stall the demo.
- **Only merged records count as accepted** in the demo's note index. One the
  checker accepts while what it builds on is still pending waits with it, and
  both join once they can be merged.
- **The receiver sees no verdict for a record it rejects or already holds:**
  `save` is never called for those, and catch-up's own offers report nothing
  to the app. Each device prints what it saved and what its own offers were
  told; a hook for every verdict is left for when BrainFrame needs one.
- **`test/example_sync_test.dart` runs it** as two processes on loopback,
  typing into each: edits crossing, a full-size record, edits made apart
  merging, both caps refused at the sender, and a file stopped by Ctrl+C
  picking up after a restart with `--state`.

**Settled while building it, on 2027-01-01:** many devices, and timestamps.

- **`peer` brings in a device,** on any device already in the engram: it
  prints an invite, the new device pastes it and prints a reply, and
  `peer <reply>` lets it in. The first device makes the engram with Enter and
  prints nothing to paste until `peer`. At most 32 devices, the connections
  one device keeps at once.
- **Each device lists the devices it knows in a note of its own,** "devices
  of" its writer, which only it writes. The others learn every device from
  it. One shared note doesn't work: a newcomer turns away records by writers
  it doesn't know yet, and a shared note's later records wait forever on
  those turned away. Each line is about 190 bytes, so under a small note
  limit no more devices can join, and at 64 bytes only two can be in the
  engram, knowing each other from their codes.
- **The devices notes go first on every connection,** a device's own before
  the others it holds, so a device that doesn't know every writer yet usually
  learns them before catching up brings it their records. That is a race,
  usually won, not an order the package keeps. If records were turned away
  anyway, the device closes its connections once it learns their writers and
  calls again. That takes about 30 seconds, the least wait between rounds of
  calls to one address. It was checked by hand, before the devices notes went
  first; the tests can't bring it about now.
- **Many devices on one machine should be called at their own loopback
  addresses,** 127.0.0.2 and on, which Linux answers. Rounds of calls to one
  address wait 30 seconds between them whatever the port (connection.md), so
  at 127.0.0.1 alone each device gains about one connection every 30
  seconds. At their own addresses, a new device connects to the one that let
  it in at once, and to the rest within about 30 seconds, as its first round
  to each ran before it knew who was there.
- **A device passes on every record it merges** to the others it is
  connected to, and fetches a file from any of them that holds it, then
  shares it in turn. So devices that never meet still sync through one that
  meets both. Offers go one at a time on each connection, as a session lets
  8 wait at most.
- **`--call` may be given up to 16 times,** and `call <host>:<port>` adds
  one, for many devices on one machine without discovery.
- **Each line starts with the time,** to the millisecond, but a code to copy
  and a note's text. How long something took to cross reads, roughly, from
  the two devices' lines. Lines name the device they concern.
- **The state file is version 1,** holding the devices known and this
  device's name.
- **The test adds three devices in a line,** a to b to c, where c joins
  through b, learns a from b's devices note, and gets a's edits and file
  through b, while a gets c's; four devices that all call each other, on
  Linux, which sync at once and all connect within a minute; and a state file
  naming 31 others, where `peer` is refused.

**Settled while building it, on 2027-01-01:** renaming a device.

- **`name <name>` renames this device** on every device. It adds a line for
  itself, under the new name, to its own devices note, and saves the name
  in `--state`. A device's line in another's note was written by whoever let
  it in, so only its own note can rename it: the last line it wrote for
  itself there gives its name, and lines others wrote still teach its keys.
  A name another known device has is refused, as when letting one in.

**Settled while building it, on 2027-01-01:** sharing a directory.

- **`directory <path>` shares a directory as it stands then:** its folders,
  empty ones too, and its files, each with whether it was executable. Not
  owners, other permission bits or times, and nothing changed afterwards.
  Links, and anything neither folder nor file, are skipped and named, since
  a link could point outside it.
- **A manifest lists it,** as a file of its own, so a directory isn't held
  to the note limit: each folder's and file's path within it, and each
  file's size and SHA-256. The files note gets one `directory` line for the
  manifest, and each device fetches the manifest, builds the folders, then
  fetches each file by its hash and puts it in place. A file at several
  paths is fetched once, and one held here already is copied, not fetched;
  each copy is then marked executable or not as its own path was. A file
  that can't be written counts as not kept, and the rest go on.
- **A receiver checks the manifest before making anything,** in
  `example/directory_manifest.dart`: at most 10,000 entries, a path at most
  512 bytes and 32 folders deep, a name at most 255 bytes, as filesystems
  take, no path absolute, empty, with `.` or `..`,
  a backslash or a control character, none listed twice, no file where a
  folder must be, and no file over the file cap. The manifest itself is at
  most 8 MiB, checked before it is fetched. So no path can leave the folder
  it is built in, under `--out`, and a name printed can't work the terminal.
- **At most two directories are unpacked at once,** as each holds its
  manifest's entries; the rest wait. Manifests are kept in `--out`, not in
  memory, and served from there, so a device passes a directory on like a
  file.
- **A restarted device builds into the same folder,** found by a marker in
  `--out` named by the manifest's hash, and skips each file already there
  with the right hash.
- **The tests** send a directory between two devices and compare the trees
  entry by entry, restart the receiver to see it find the same folder, and
  pass one through a middle device; the manifest's limits are tested on
  their own, with hostile manifests.

## How we will know it works

- A record or file over its cap is refused before anything is kept, and one
  that runs past its declared length is refused at once
- Every malformed header and body is rejected, with its reason, and none
  crashes the parser
- A forged or altered record is rejected before anything is decrypted
- A record in an unknown schema, or sealed with a key not held yet, is
  quarantined, not rejected
- The same edit ID with other content is reported as conflicting
- Two engrams in step exchange only bucket hashes
- A record refused once is offered again for 56 bytes, never sent again in
  full
- Nothing is acknowledged before the app confirms it is stored
- A record or file that stalls is dropped after 10 seconds, and its place
  freed
- Records held stay within 16 MiB however many connections, one full-size
  record per peer, and one that arrives too slowly is dropped
- A receiver that is busy still answers pings, and its connections stay up
- A file is never held whole, its hash is checked, and a broken transfer
  resumes from the next piece
- The wire format test fails when `crdt_lf`'s change schema changes
- The demo exchanges edits and a file between two devices, including a
  full-size record, and merges edits made while apart
