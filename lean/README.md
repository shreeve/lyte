# The transport's counters and reliable delivery, proved in Lean

Lean 4 models of the replay window, counter reconstruction, and nonces in
[`NoiseTransport.swift`](../Wire/Sources/LyteWire/Crypto/Noise/NoiseTransport.swift),
and of the ordered stream in
[`ArqEndpoint.swift`](../Wire/Sources/LyteWire/Arq/ArqEndpoint.swift), with proofs
about them and a check that the Swift agrees. Nothing here ships, and
building Lyte does not need Lean.

```sh
brew install elan-init     # once; elan fetches the version in lean-toolchain
Scripts/CI/test-lean.sh    # proofs, then Swift against the models
```

## What is proved

### Counters

| Theorem | Says |
|---|---|
| [`no_replay`](Lyte/Receive.lean) | Whatever arrives, in any order and any number of times, no counter is accepted twice on a channel |
| [`accepted_is_authentic`](Lyte/Receive.lean) | A datagram is accepted only at the counter the peer sealed it at |
| [`forgery_changes_nothing`](Lyte/Receive.lean) | A forgery is refused and never moves the window |
| [`genuine_accepted`](Lyte/Receive.lean), [`first_accepted`](Lyte/Receive.lean) | A real datagram is accepted on first arrival from 63 behind the newest to 32,767 ahead; a channel's first arrival is accepted if it is one of the first 65,536 sent |
| [`recovers`](Lyte/Receive.lean) | After eight refusals in a row, a real datagram is accepted from anywhere up to 327,680 ahead |
| [`refusal_counts`](Lyte/Receive.lean) | Every refusal counts toward those eight, whatever its reason |
| [`send_iff`](Lyte/Send.lean) | `seal` works exactly when `seq` is 1 to 32,767 ahead of the last one |
| [`no_nonce_reuse`](Lyte/Send.lean) | Whatever callers ask for, on any mix of channels, no nonce repeats under one key |

### Reliable delivery

These hold however the network loses, repeats, and reorders datagrams, and whenever
either end chooses to send, so for every timer and resend rule.

| Theorem | Says |
|---|---|
| [`in_order_once`](Lyte/Reliable.lean) | What has been delivered is exactly the first messages sent, each once and in order |
| [`drained_means_delivered`](Lyte/Reliable.lean) | Once the sender has nothing unacknowledged, every message it sent has been delivered |
| [`round_trip_progress`](Lyte/Reliable.lean) | From any state with something unacknowledged, one round trip that gets through acknowledges the oldest segment |
| [`never_beyond_window`](Lyte/Reliable.lean) | An honest sender never overruns the receiver |
| [`ack_never_refused`](Lyte/Reliable.lean) | An honest ACK is never taken for a forgery |
| [`accepted_in_reach`](Lyte/Reliable.lean) | The replay window refuses datagrams 64 or more behind the newest, which keeps the stream's 16-bit numbers unambiguous |

### Cutting a frame into shards

[`Geometry.lean`](Lyte/Geometry.lean) models `FecGeometry`, `FecGeometryTable`, and
`FecField`.

| Theorem | Says |
|---|---|
| `split_is_the_frame` | Laid end to end, the data shards are the frame: every byte once and in order |
| `ladder_cuts`, `shard_fits` | Every frame the table has room for is cut, with at least one parity shard, at most 255 shards in all, and none empty or over 1,112 bytes |
| `same_geometry` | From any one shard the receiver reads back the geometry the sender used |
| `decoded_is_valid` | Whatever a field says, a shard is taken only with a geometry that can be cut |

### Putting frames back together

[`Assembly.lean`](Lyte/Assembly.lean) models `VideoAssembler`. Shards may be lost,
repeated, and reordered, and the clock may do anything.

| Theorem | Says |
|---|---|
| `every_number_once` | From the first number settled on, every frame is released or reported skipped, exactly once and in order |
| `released_is_sent` | A released frame is byte for byte the one sent under that number, and enough distinct shards of it had arrived |
| `enough_is_whole` | A frame still held is whole as soon as enough of its shards are in, whichever they are |
| `nothing_waits_long` | A whole frame waits only for one before it, fewer than the holdback limit wait at once, and nothing is held past the stale limit |

### Asking for repairs

[`Repair.lean`](Lyte/Repair.lean) models `ClientNackPolicy`, one frame at a time, and the
retry timer of `ClientIdrRecovery`.

| Theorem | Says |
|---|---|
| `every_ask_ends` | However the answer goes missing, by the first beat after the deadline the frame has decoded or a keyframe has been asked for |
| `impossible_is_answered` | When parity cannot save a frame, a keyframe is asked for at once, unless a repair is awaited |
| `asked_once` | While the policy remembers a frame, it asks for each shard at most once |
| `third_request_is_heard`, `ignored_is_answered` | The host ignores a keyframe request only while a newer keyframe may be on its way, and never three in a row on account of one |

### Recovering the picture

[`Keyframe.lean`](Lyte/Keyframe.lean) models the Mac client from the assembler to the
renderer: `ClientIdrRecovery`, the session core, and the renderer handoff on its own
queue, in every interleaving, with the renderer failing or stalling at any moment.

| Theorem | Says |
|---|---|
| `never_torn` | The renderer is never given an inter frame without the frame before it |
| `behind_means_asking` | Once everything on its way has landed, the client is asking for a keyframe or the renderer has the newest frame |
| `one_keyframe_heals` | From any such state, one keyframe that gets through is shown and ends the asking |

All of them rest on Lean's three standard axioms only; the script fails otherwise.

## What is assumed

- **The cryptography.** A sealed datagram opens under the one counter it was sealed
  at, and a forgery under none. Noise, ChaCha20-Poly1305, and CPace are not modeled.
- **No rekeying.** Wire v1 never rekeys, so the previous-epoch key is left out.
- **Honest ends, for delivery.** Every accepted datagram comes from the peer, by
  `accepted_is_authentic`, and the peer runs this code. A message over the size
  limit, which `send` refuses, is not modeled.
- **Only the ordered stream.** One-shot groups are not modeled. Neither is time: that
  a timer always fires soon enough is tested, not proved.
- **The erasure code.** Any `k` distinct shards of a frame rebuild it. The tests check
  that; Reed-Solomon itself is not modeled.
- **Honest video.** The host's frames look like frames, and each refers only to the one
  numbered just before it. Frame numbers do not wrap: 32 bits last two years at 60 a second.
- **What the client can see.** A frame lost whole with nothing after it leaves no trace
  until the next one, so the newest frame means the newest the client has heard of.
- **Keyframe requests.** `third_request_is_heard` takes a request to be at most half a
  second on its way, and the host's rule is modeled but not replayed: Host's own tests
  check it.
- **The assembler's loss guesses,** which decide when to ask for a repair and never what
  is released, and the browser's playout, are left out.
- **Fewer than 2^64 datagrams per channel.** Counters are natural numbers here and
  `UInt64` in Swift.

## Does the Swift agree?

The proofs are about the models. [`TransportCases.lean`](TransportCases.lean) runs
the same definitions over recoveries across chosen gaps and 300 random runs of loss,
reordering, repeats, forgeries, and oversized jumps, and writes down every result.
[`LeanTransportTests`](../Wire/Tests/LyteWireTests/Crypto/Noise/LeanTransportTests.swift)
replays them, about 68,000 steps, through a real pair of transports with real
encryption. [`ArqCases.lean`](ArqCases.lean) does the same for the ordered stream,
through the 16-bit wrap and with segments and ACKs no honest end would send, and
[`LeanArqTests`](../Wire/Tests/LyteWireTests/Arq/LeanArqTests.swift) replays its
175,000 steps through a real pair of endpoints. That is strong evidence, not proof:
they cover the runs they make.

[`GeometryCases.lean`](GeometryCases.lean), [`AssemblyCases.lean`](AssemblyCases.lean),
[`RepairCases.lean`](RepairCases.lean), and [`KeyframeCases.lean`](KeyframeCases.lean) do
the same for video, replayed by
[`LeanGeometryTests`](../Wire/Tests/LyteWireTests/Fec/LeanGeometryTests.swift) (21,000
lines), [`LeanAssemblyTests`](../Wire/Tests/LyteWireTests/Video/LeanAssemblyTests.swift)
(25,000), [`LeanRepairTests`](../Client/Tests/LyteClientSessionTests/LeanRepairTests.swift)
(40,000), and
[`LeanKeyframeTests`](../Client/Tests/LyteTransportTests/LeanKeyframeTests.swift) (35,000).
In the last, no queued frame reaches its deadline, and messages arrive one at a time.
