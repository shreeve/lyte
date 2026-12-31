# Counters, reliable delivery, negotiation, and setup, proved in Lean

Lean 4 models of the replay window, counter reconstruction, and nonces in
[`NoiseTransport.swift`](../Wire/Sources/LyteWire/Crypto/Noise/NoiseTransport.swift),
and of the ordered stream in
[`ArqEndpoint.swift`](../Wire/Sources/LyteWire/Arq/ArqEndpoint.swift), and of
capability negotiation and session setup, with proofs about them and a check that the Swift agrees. Nothing here ships, and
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

### Capability negotiation

[`Negotiation.lean`](Lyte/Negotiation.lean) models `Capabilities` and
`CapabilityNegotiator`, whatever the two ends declare.

| Theorem | Says |
|---|---|
| [`ends_agree`](Lyte/Negotiation.lean), [`intersect_comm`](Lyte/Negotiation.lean) | Once both ends have agreed, they agreed to the same set, whatever each declared, unknown keys included |
| [`nothing_undeclared`](Lyte/Negotiation.lean), [`nothing_lost`](Lyte/Negotiation.lean) | The agreement is exactly what both declared, and never above either end's limit |
| [`omitted_is_unsupported`](Lyte/Negotiation.lean) | Leaving out an optional key is the same as declaring it unsupported |
| [`images_iff`](Lyte/Negotiation.lean) | Clipboard images are on only when both ends declared both keys 10 and 12 |
| [`first_declaration_decides`](Lyte/Negotiation.lean) | Repeated, late, or changed declarations change nothing |
| [`operative_in_bounds`](Lyte/Negotiation.lean) | No proposal moves the datagram size outside the floor and the agreed ceiling |
| [`ctrl_finds_agreement`](Lyte/Negotiation.lean) | A gated CTRL message always finds its reader already agreed |
| [`bulk_can_come_early`](Lyte/Negotiation.lean), [`bulk_after_agreement`](Lyte/Negotiation.lean) | Channel 8 can arrive before its reader has agreed, and is never refused after, so a reader must leave it unacknowledged until then |
| [`send_rule_never_harsher`](Lyte/Negotiation.lean), [`slow_client_has_send_rule`](Lyte/Negotiation.lean) | A host may take key 17's silence rule from its own declaration: it never freezes earlier for it, and a client that has slowed its reports always has a host that uses it |

### Session setup

[`Setup.lean`](Lyte/Setup.lean) models the client's `ClientHandshakeInitiator` and the
host's `HandshakeGate`, `HandshakeAcceptor`, and unconfirmed `Session`. First messages may
be lost, delayed, repeated, altered, or replayed from any address.

| Theorem | Says |
|---|---|
| [`confirmed_is_joined`](Lyte/Setup.lean) | The host commits only to a session that dial's own client has joined, never to a replay |
| [`joined_is_real`](Lyte/Setup.lean) | A client joins only a session the host made for its own dial, and no two dials join the same one |
| [`one_session_per_dial`](Lyte/Setup.lean) | Until the host has answered more than 1,024 dials, each gets one session at most |
| [`confirmed_is_safe`](Lyte/Setup.lean) | No first message, old or new, touches a confirmed session |
| [`repeat_same_answer`](Lyte/Setup.lean), [`resend_connects`](Lyte/Setup.lean) | A repeated first message gets the same answer, and one that gets through connects |
| [`answer_outlives_dial`](Lyte/Setup.lean) | An answer lives at least 12 seconds past its dial's first send |
| [`rested_gate_admits`](Lyte/Setup.lean), [`fresh_dial_connects`](Lyte/Setup.lean) | However a flood left the gate, once the client's budgets have rested a fresh dial is admitted, and one round trip connects it if no confirmed session is in the way |
| [`work_is_bounded`](Lyte/Setup.lean) | Whatever arrives, and whatever the full memories have forgotten, key exchanges stay within the two budgets |
| [`spent_cookie_refused`](Lyte/Setup.lean) | A cookie is admitted once, until 256 others have been |
| [`quiet_client`](Lyte/Setup.lean) | A client answers at most one challenge for each first message it sends |

Two things can go wrong. A delayed first message from an earlier dial can replace an
answer its client has already joined
([`delayed_dial_strands_the_next`](Lyte/Setup.lean)); that client is then
[`stranded`](Lyte/Setup.lean) and must notice the silence and dial again. And a dial
whose answer was replaced is refused for good
([`displaced_dial_is_refused`](Lyte/Setup.lean)), so only a fresh dial connects.

All of them rest on Lean's three standard axioms only; the script fails otherwise.

## What is assumed

- **The cryptography.** A sealed datagram opens under the one counter it was sealed
  at, and a forgery under none. Noise, ChaCha20-Poly1305, and CPace are not modeled.
- **No rekeying.** Wire v1 never rekeys, so the previous-epoch key is left out.
- **Setup's cryptography.** Only a dial's client can read an answer to it, only the two
  ends hold a session's keys, and only the host can make a cookie that verifies. Pairing
  is not modeled, nor is the host's list of paired clients.
- **Setup's timing.** That a client notices silence, and that a dead confirmed session
  closes, are left to the session's own clocks, which are not modeled here.
- **Honest ends, for delivery.** Every accepted datagram comes from the peer, by
  `accepted_is_authentic`, and the peer runs this code. A message over the size
  limit, which `send` refuses, is not modeled.
- **Only the ordered stream.** One-shot groups are not modeled. Neither is time: that
  a timer always fires soon enough is tested, not proved.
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
[`NegotiationCases.lean`](NegotiationCases.lean) and
[`LeanNegotiationTests`](../Wire/Tests/LyteWireTests/Capabilities/LeanNegotiationTests.swift)
do it for negotiation, over 23,000 lines, and [`SetupCases.lean`](SetupCases.lean) and
[`LeanSetupTests`](../SystemTests/Tests/LyteClientHostTests/LeanSetupTests.swift) for
setup, over 15,000, with real clients, a real acceptor, and real sessions. That is strong evidence, not proof:
they cover the runs they make.
