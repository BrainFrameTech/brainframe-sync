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
