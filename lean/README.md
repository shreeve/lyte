# Lyte's protocol rules, proved in Lean

Lean 4 models of the rules that decide whether a session works, with proofs about them
and a check that the Swift agrees. Each section below names the Swift it models. Nothing
here ships, and building Lyte does not need Lean.

```sh
brew install elan-init     # once; elan fetches the version in lean-toolchain
Scripts/CI/test-lean.sh    # proofs, then Swift against the models
```

## What is proved

### Counters

These and the reliable delivery below model
[`NoiseTransport.swift`](../Wire/Sources/LyteWire/Crypto/Noise/NoiseTransport.swift) and
[`ArqEndpoint.swift`](../Wire/Sources/LyteWire/Arq/ArqEndpoint.swift).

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

### Freezing and recovering

[`Freeze.lean`](Lyte/Freeze.lean) models `SessionStateMachine`, and the host's lane with
its probes over a path that stops and starts. The timed results take three figures: how
late the shell may be to a timer, the longest round trip, and when the path came back.

| Theorem | Says |
|---|---|
| `live_path_never_freezes` | While beacons get through, a session never freezes, whatever else is lost and however still the screen |
| `freeze_ends_soon`, `shipped_figures` | Once the path is back, a freeze ends within 100 ms, the shell's lateness, and one round trip: 310 ms for a shell 10 ms late and a 200 ms round trip |
| `dead_path_freezes` | A path that is really dead does freeze the session, one bar after the unanswered send |
| `one_keyframe_per_freeze` | Video stops only on entering a freeze, and every restart brings exactly one keyframe |
| `mode_is_what_was_sent` | The host's mode is always the last one it sent |
| `deadline_exact`, `closed_stays` | A timer neither spins nor is slept through, and a closed session stays closed |
| `time_passes` | The promises never stop the clock, so the timed results are not empty |

### Changing network path

[`Path.lean`](Lyte/Path.lean) models `PathValidator`, whoever sends it what.

| Theorem | Says |
|---|---|
| `only_proven_paths` | Media goes only to the first path, or to one that returned the token minted for it |
| `never_amplifies` | A path being checked is never sent more than three times what it sent, resent challenges included |
| `answer_moves_video`, `every_move_brings_a_keyframe` | The right answer moves media at once, with a keyframe and the old path kept as the fallback |
| `straggler_cannot_flip` | Only a datagram sent after the newest one the present path delivered on its channel moves media back |
| `no_spin`, `nothing_before_next` | A timer leaves nothing due, and nothing is due before it |

### Finding the host again

[`Roam.lean`](Lyte/Roam.lean) models `RoamingPolicy`, whatever scans, dials, timers, and
network changes report, in any order.

| Theorem | Says |
|---|---|
| `always_hunting` | A client that lost its session is dialing, or will within 30 s, for as long as it takes |
| `search_never_stalls` | While it looks, a scan is under way, scheduled, or waiting on a dial |
| `healthy_session_is_kept` | Nothing but its own end or Reconnect gives up a session that is not silent |
| `path_change_dials_sighting` | On a silent session, a network change at once dials a host already in sight |
| `no_spin` | Two passes at one instant finish the work due then |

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

### Counting what was lost

[`Ledger.lean`](Lyte/Ledger.lean) models the client's `SeqGapTracker` and the loss count in
the host's `RateEstimator`. Datagrams, and the reports about them, may be lost, repeated,
and reordered.

| Theorem | Says |
|---|---|
| `late_is_not_lost` | A datagram that arrived before the newest report the host has heard was made is not counted as lost, however late it was |
| `lost_is_new_holes` | The count is exactly the datagrams missing in the newest report, less those missing where the last second opened, and never below zero |
| `reordering_is_not_loss` | If the newest report has nothing missing, nothing is counted |
| `missing_is_holes` | The client's `missing` is the number of datagrams between the lowest and highest seen that it has not seen |
| `refund_has_arrivals` | `missing` never falls by more than the datagrams that arrived, so the host refuses no honest report |

The count can be too low. A datagram already missing when the last second opened, and
filled since, takes one off it, so real loss can be hidden by as many datagrams as were
late at that moment. The second opens at the newest report heard before it.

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
- **No time in reliable delivery.** That a resend timer fires soon enough is tested, not
  proved. A one-shot group the receiver gives up is never delivered or acknowledged, and
  its sender is not told.
- **For freezing,** whole microseconds, and an answer that comes while its beacon is
  still among the 32 the host remembers: about 1.6 s while it probes.
- **For paths,** that nobody guesses a random 64-bit token, and that a channel's
  sequence numbers in question lie within 32,767 of each other.
- **For finding the host,** that the driver answers every scan and dial, and ports and
  identities are left out of the model.
- **One-shots sent by `sendOneShot(message:now:)`.** Ids a caller picks for itself are
  not modeled.
- **The stream and one-shots apart.** Each is proved alone. That they do not disturb
  each other in one endpoint is checked by the traces, which mix them.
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
- **For counting loss,** that a late datagram is fewer than 4,096 behind the highest seen,
  which the replay window already demands, that a report's totals are less than 2^31 from
  those of the newest one heard before it, and that the client's 16-bit numbers in question
  lie within 32,767 of each other. One channel is followed. The host adds the channels up,
  and takes off video it dropped itself before sending; neither is modeled, nor is the cap
  of 256 samples, past which the count covers less than a second.
- **Fewer than 2^64 datagrams per channel.** Counters are natural numbers here and
  `UInt64` in Swift.

## Does the Swift agree?

The proofs are about the models. Each trace generator runs the same definitions over
long random runs, with loss, repeats, reordering, forgeries, and times on, just before,
and just after each deadline, and writes down every result. A Swift test replays them
through the real code.

| Traces | Replayed by | Through | Lines |
|---|---|---|---|
| [`TransportCases`](TransportCases.lean) | [`LeanTransportTests`](../Wire/Tests/LyteWireTests/Crypto/Noise/LeanTransportTests.swift) | A pair of transports, with real encryption | 68,000 |
| [`ArqCases`](ArqCases.lean) | [`LeanArqTests`](../Wire/Tests/LyteWireTests/Arq/LeanArqTests.swift) | A pair of endpoints, through the 16-bit wrap | 175,000 |
| [`OneShotCases`](OneShotCases.lean) | [`LeanOneShotTests`](../Wire/Tests/LyteWireTests/Arq/LeanOneShotTests.swift) | A pair of endpoints, beside stream traffic, through the wrap of the ids | 350,000 |
| [`NegotiationCases`](NegotiationCases.lean) | [`LeanNegotiationTests`](../Wire/Tests/LyteWireTests/Capabilities/LeanNegotiationTests.swift) | The codec and a pair of negotiators | 23,000 |
| [`SetupCases`](SetupCases.lean) | [`LeanSetupTests`](../SystemTests/Tests/LyteClientHostTests/LeanSetupTests.swift) | Real clients, a real acceptor, and real sessions | 15,000 |
| [`FreezeCases`](FreezeCases.lean) | [`LeanFreezeTests`](../Host/Tests/HostSessionTests/LeanFreezeTests.swift) | The session machine in both roles, and the host's lane | 58,000 |
| [`PathCases`](PathCases.lean) | [`LeanPathTests`](../Host/Tests/HostSessionTests/LeanPathTests.swift) | The path validator | 36,000 |
| [`RoamCases`](RoamCases.lean) | [`LeanRoamTests`](../Client/Tests/LyteClientCoreTests/LeanRoamTests.swift) | The roaming policy | 40,000 |
| [`GeometryCases`](GeometryCases.lean) | [`LeanGeometryTests`](../Wire/Tests/LyteWireTests/Fec/LeanGeometryTests.swift) | The shard split and its field | 21,000 |
| [`AssemblyCases`](AssemblyCases.lean) | [`LeanAssemblyTests`](../Wire/Tests/LyteWireTests/Video/LeanAssemblyTests.swift) | The frame assembler | 25,000 |
| [`RepairCases`](RepairCases.lean) | [`LeanRepairTests`](../Client/Tests/LyteClientSessionTests/LeanRepairTests.swift) | The repair policy and the keyframe requester | 40,000 |
| [`KeyframeCases`](KeyframeCases.lean) | [`LeanKeyframeTests`](../Client/Tests/LyteTransportTests/LeanKeyframeTests.swift) | The session core and the renderer handoff; no queued frame reaches its deadline, and messages arrive one at a time | 35,000 |
| [`LedgerCases`](LedgerCases.lean) | [`LeanLedgerTests`](../SystemTests/Tests/LyteClientHostTests/LeanLedgerTests.swift) | The gap tracker, the report codec, and the rate estimator, through both wraps | 38,000 |

That is strong evidence, not proof: they cover the runs they make.
