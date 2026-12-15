# Low-resource targets

The smallest peer is a Raspberry Pi with 512 MB of RAM, which leaves the whole
app about 448 MB. Code fits that budget everywhere; there is no Pi-only path.

- **Bound everything a remote peer controls.** Record sizes, dependency counts,
  queues, open requests and connections all have a stated limit. Check a length
  before allocating for it, including in data not yet authenticated.
- **Stream files.** Never hold a whole file in memory.
- **Iterate, don't accumulate.** Never hold every record of an engram at once.
- **Limits are the same on every peer.** A record one peer accepts and another
  refuses for its size would split the history.
- **Prove each limit with a test** that an unbounded version would fail on any
  machine, and give that test a timeout.
