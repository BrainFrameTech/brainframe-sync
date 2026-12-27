# Changelog

## 0.0.1

- Package scaffold.
- Peer discovery on the local network, over mDNS.
- `Announcement`, `CandidateTable` and `LocalNetworkAccessDenied` are public,
  for other implementations of discovery.
- The Noise handshake for connections, internal until connections exist.
- The knock, and both ends of a call over any byte stream, also internal.
- Calls over TCP, the limits on incoming calls, and framed encrypted
  messages, also internal. A knock can now mix members of several engrams.
- The connection manager, also internal: one connection for each peer and
  ensemble, chosen by the peer with the lower key; pings and dropping silent
  connections; at most 32 connections, taking turns; and closing a removed
  member's connections.
- Calling out, also internal: rounds of calls to each device discovery finds,
  with members missed at an address remembered, a wait after rounds that
  connect nothing, a budget of failed knocks, at most 4 calls at once, and
  calling again for engrams that lost their place. The app now lists each
  engram's members.
- Limits found in review: proved calls wait for the app at most 10 seconds,
  16 at a time; at most 16 of the app's answers are awaited while answering
  knocks; rounds stop when their device is forgotten or the network changes,
  and so do their calls, up to taking the connection; a call being taken is
  refused if membership changes meanwhile; at most 512 calls wait for a turn;
  the app has 10 seconds to give each member it lists, and rounds don't wait
  for it to cancel a list; a membership change checks every connection at
  once, closing those not confirmed in 10 seconds; errors from the app go to a
  new `onAppError`; and a connection holds at most 4 messages waiting to
  leave.
- The public API: `SyncPeer` listens, announces, calls the devices it finds,
  and hands the app each connection once it is ready. The keys, `EnsembleId`,
  `ConnectionPolicy`, `ConnectionLimits` and `Connection` are public; the
  handshake, the knock, the wire format and the connection manager stay
  internal.
  `ConnectionKey.parse` reads a key back from its text form.
- Where the other peer has the lower key, a member is called at one address
  at a time. A device announced at two, such as a network and a container
  bridge, could otherwise be left with no connection.
- `example/connect.dart` connects two devices introduced by hand, and passes
  typed messages between them.
