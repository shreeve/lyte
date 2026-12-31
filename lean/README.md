# The transport's counters, proved in Lean

A Lean 4 model of the replay window, counter reconstruction, and nonces in
[`NoiseTransport.swift`](../Wire/Sources/LyteWire/Crypto/Noise/NoiseTransport.swift),
with proofs about them and a check that the Swift agrees. Nothing here ships, and
building Lyte does not need Lean.

```sh
brew install elan-init     # once; elan fetches the version in lean-toolchain
Scripts/CI/test-lean.sh    # proofs, then Swift against the model
```

## What is proved

| Theorem | Says |
|---|---|
| [`no_replay`](Lyte/Receive.lean) | Whatever arrives, in any order and any number of times, no counter is accepted twice on a channel |
| [`accepted_is_authentic`](Lyte/Receive.lean) | A datagram is accepted only at the counter the peer sealed it at |
| [`forgery_changes_nothing`](Lyte/Receive.lean) | A forgery is refused and never moves the window |
| [`genuine_accepted`](Lyte/Receive.lean), [`first_accepted`](Lyte/Receive.lean) | A real datagram is accepted on first arrival from 63 behind the newest to 32,767 ahead; a channel's first arrival is accepted if it is one of the first 65,536 sent |
| [`recovers`](Lyte/Receive.lean) | After eight refusals in a row, a real datagram is accepted from up to 327,680 ahead, except in the last 64 places of a wrap |
| [`recovery_gap`](Lyte/Receive.lean) | That exception is real: one full wrap ahead is always refused as a replay |
| [`send_iff`](Lyte/Send.lean) | `seal` works exactly when `seq` is 1 to 32,767 ahead of the last one |
| [`no_nonce_reuse`](Lyte/Send.lean) | Whatever callers ask for, on any mix of channels, no nonce repeats under one key |

They rest on Lean's three standard axioms only; the script fails otherwise.

## What is assumed

- **The cryptography.** A sealed datagram opens under the one counter it was sealed
  at, and a forgery under none. Noise, ChaCha20-Poly1305, and CPace are not modeled.
- **No rekeying.** Wire v1 never rekeys, so the previous-epoch key is left out.
- **Fewer than 2^64 datagrams per channel.** Counters are natural numbers here and
  `UInt64` in Swift.

## Does the Swift agree?

The proofs are about the model. [`TransportCases.lean`](TransportCases.lean) runs
the same definitions over recoveries across chosen gaps and 300 random runs of loss,
reordering, repeats, forgeries, and oversized jumps, and writes down every result.
[`LeanTransportTests`](../Wire/Tests/LyteWireTests/Crypto/Noise/LeanTransportTests.swift)
replays them, about 68,000 steps, through a real pair of transports with real
encryption. That is strong evidence, not proof: it covers the runs it makes.
