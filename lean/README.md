# The transport's counters and reliable delivery, proved in Lean

Lean 4 models of the replay window, counter reconstruction, and nonces in
[`NoiseTransport.swift`](../Wire/Sources/LyteWire/Crypto/Noise/NoiseTransport.swift),
and of the ordered stream and one-shot groups in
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

### One-shot messages

A one-shot's 16-bit id comes around after 65,535 of them, so these also show that an
id never stands for two messages at once. They hold for every timer and resend rule,
and even if the receiver gives a group up at any moment.

| Theorem | Says |
|---|---|
| [`one_shots`](Lyte/OneShot.lean) | Each one-shot is delivered at most once, whole and unmodified, and one reported acknowledged has been delivered |
| [`next_id_free`](Lyte/OneShot.lean) | The next id is never 0, no unacknowledged one-shot uses it, and the receiver has forgotten the last one that did |
| [`send_succeeds`](Lyte/OneShot.lean) | A one-shot is not held back while every unacknowledged one is among the last 8,190 sent |
| [`one_shot_ack_never_refused`](Lyte/OneShot.lean) | An honest ACK is never taken for a forgery |
| [`one_shots_never_stuck`](Lyte/OneShot.lean) | While any one-shot is unacknowledged and the receiver has given none of them up, one can move: it has a segment to cut, or one round trip that gets through acknowledges its oldest. So the limit on open groups never holds them all back |

All of them rest on Lean's three standard axioms only; the script fails otherwise.

## What is assumed

- **The cryptography.** A sealed datagram opens under the one counter it was sealed
  at, and a forgery under none. Noise, ChaCha20-Poly1305, and CPace are not modeled.
- **No rekeying.** Wire v1 never rekeys, so the previous-epoch key is left out.
- **Honest ends, for delivery.** Every accepted datagram comes from the peer, by
  `accepted_is_authentic`, and the peer runs this code. A message over the size
  limit, which `send` refuses, is not modeled.
- **No time.** That a timer always fires soon enough is tested, not proved. A group
  the receiver gives up is never delivered or acknowledged, and its sender is not told.
- **One-shots sent by `sendOneShot(message:now:)`.** Ids a caller picks for itself are
  not modeled.
- **The stream and one-shots apart.** Each is proved alone. That they do not disturb
  each other in one endpoint is checked by the traces, which mix them.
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
175,000 steps through a real pair of endpoints.
[`OneShotCases.lean`](OneShotCases.lean) sends one-shots through the wrap of their
ids beside ordered-stream traffic, and
[`LeanOneShotTests`](../Wire/Tests/LyteWireTests/Arq/LeanOneShotTests.swift) replays
those 350,000 steps. That is strong evidence, not proof:
they cover the runs they make.
