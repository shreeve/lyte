# Lyte-UDP

The current wire protocol, summarized from `LyteWire` and the frozen
vectors. Byte layouts are normative in
[`Wire/Vectors/README.md`](../Wire/Vectors/README.md) and in the vector
files themselves; each section below names the file that pins it. When this
page and a vector disagree, the vector wins and this page is wrong.

Why the protocol has this shape is recorded in the
[Lyte-UDP decision](decisions/20260720-215100-lyte-udp-decision.md) and the
historical pillar documents under [history/](history/). Those pillars
predate the code (they assume QUIC, full-range color and a PipeWire master
clock); do not read them as the current contract.

## Principles

- The native path uses UDP. In the [browser path](BROWSER.md#viewer)
  WebTransport over QUIC carries each datagram to Janus, which forwards
  it over UDP. Both endpoints use the same Lyte-UDP wire format.
- Every datagram after the handshake is sealed with ChaCha20-Poly1305; the
  envelope header is the AAD.
- Feature messages are capability-negotiated, session-scoped,
  size-bounded, consent-gated and never payload-logged.
- New semantics ship as new CTRL types, new capability keys or new vector
  files. Committed vector files never change (see
  [Versioning](#versioning-and-vectors)).

## Datagram budget

| Limit | Bytes | Source |
|---|---|---|
| Envelope header | 24 (+ TLV block) | `WireBudget.envelopeByteCount` |
| Plaintext shard | ≤ 1112 | `WireBudget.maxPlaintextShardByteCount` |
| Wire payload (ciphertext + 16 B tag) | ≤ 1128 | `WireBudget.maxWirePayloadByteCount` |
| Datagram | ≤ 1152 | `WireBudget.maxDatagramByteCount` |

Capability key 8 (`maxDatagramBytes`) can declare a larger ceiling, and
it is the one key a host CapabilityUpdate (0x11) may renegotiate, but the
raise is dormant in v1: no v1 host proposes one, every layer enforces the
constants above, and no end applies an agreed value past 1152.

## Envelope

24 bytes, little-endian: `chan u8 ‖ flags u8 ‖ seq u16 ‖ frame u32 ‖
timestamp u64 ‖ fec u64`, then an optional TLV block
(`count u8 (type u8 len u8 value)*`) when flags bit 0 is set. `seq` is a
per-channel serial number; `frame` is the frame number, audio packet number
or FEC group id; `timestamp` is microseconds in the sender's monotonic
domain.

TLV types: `0x00` invalid, `0x01` connection id (migration), `0x02` wire
major version (reserved, unused in v1: the major rides the first Noise
handshake payload byte and must match exactly), `0x03` last input seq.
Unknown TLV types are skipped by consumers and preserved by the codec.

Pinned by `envelope-v1.json`, `session-v1.json` (conn-id TLV),
`control-v1.json` (lastInputSeq TLV).

## Channels and priority

| chan | Name | Delivery | Send priority |
|---|---|---|---|
| 0 | CTRL | ARQ ordered stream (group 0) + ARQ-exempt datagrams | control |
| 1 | audio | unreliable, RS-FEC | audio |
| 2 | video-active | unreliable, RS-FEC + NACK repair | fresh video (repairs: video tail) |
| 3 | feedback | unreliable, 25–50 ms reports (a 2 s heartbeat when idle under key 17), client → host | — |
| 4 | video-idle | registered, unused in v1 | — |
| 5–7 | reserved | never sent; dropped on receive | — |
| 8 | bulk transfer | ARQ ordered stream | bulk (last) |
| 9–255 | feature channels | ARQ; unused in v1 | — |

Send priority is the host pacer's (`PacerClass` in `HostCore/Pacer.swift`),
highest first: control and input > audio > fresh video > video tail (NACK
repairs) > bulk. The client has no pacer. No v1 message rides the feature channels 9–255, so the
pacer has no class for them.

## FEC

The envelope's `fec` field is `shardIndex u8 ‖ dataShards u8 ‖
parityShards u8 ‖ scheme u8 ‖ groupByteCount u24 ‖ reserved u8`. Scheme
`0x01` is Reed-Solomon over GF(2⁸) (nanors); one group is at most 255
shards. Shards are balanced: every data shard but the last is
`ceil(group / k)` bytes. Video groups are one frame; audio groups are four
5 ms Opus packets plus two parity (RS 4+2).

A video frame's shards carry contiguous chan-2 seqs in shard-index order,
so any one shard names the group's seq range; a repair is a fresh datagram
with its own seq. The host assigns chan-2 seqs as its pacer releases each
datagram, so chan-2 seqs reach the wire in ascending order and a datagram
the host drops before sending consumes none. That is sender behavior, not
a wire-format change.

Pinned by `fec-v1.json` (field, geometry ladder, recovery matrices) and
`video-v1.json` (packetize and assembly scenarios over
`video-corpus-v1/`).

## Handshake

```text
client                                   host
0x05 ‖ Noise IK msg1          ──►
                              ◄──        0x13 retry challenge (under load)
0x14 ‖ cookie ‖ msg1          ──►
                              ◄──        0x06 ‖ Noise IK msg2
sealed traffic, both ways; in a streaming session each side's first ARQ
message is 0x0F (a pairing-only run opens with share A, 0x0B)
```

- Suite `Noise_IK_25519_ChaChaPoly_SHA256`. The client knows the host's
  static key from pairing. The first handshake payload byte each way is
  the wire major version (1); a mismatch aborts before any transport key.
- The client sends one message 1 and retransmits the same bytes on a
  schedule `ClientHandshakeInitiator.Retry` owns — by default 5
  transmissions 1 s apart; a connect's first dial allows 5 × 2 s
  (`.firstDial`), its later rounds and roaming probes 3 × 700 ms
  (`.redial`) — so a late answer to any copy completes the transcript.
  Answering a retry challenge spends no attempt; the client answers at
  most one challenge per message-1 transmission.
- The listening host admits message 1 through one process-wide
  `HostSession.HandshakeAcceptor`, whose state outlives every session it
  answers; its token bucket (`HandshakeGate`) rate-limits message 1. A
  message 1 the bucket cannot admit, and every un-cookied message 1 while arrivals exceed the flood threshold
  (cookie mode), draws a stateless RetryChallenge instead of a drop: a
  24-byte HMAC cookie that binds the client tuple, a timestamp (30 s
  lifetime) and message 1 verbatim. Verified cookies spend from their own
  budget, each source IP (an IPv6 /64) from a small share of it; an
  admission spends both budgets or neither. The cookie itself still binds
  address and port. A replay of any of the last 256 admitted cookies is
  dropped; an older one still spends from both budgets.
- Message 1 carries no freshness, so a replayed one authenticates again.
  The host therefore commits to a client only when it proves key
  possession: its first authenticated transport datagram. Until then a
  verbatim repeat of the answered message 1 gets the same message 2 again
  (on the tuple that sent it), and a newer message 1 that authenticates
  replaces the unconfirmed handshake. An unconfirmed host sends nothing
  timer-driven: the session-start beacon and its capability declaration
  leave once with message 2, and the 1 Hz beacons and ARQ retransmits
  start only after the client's first authenticated datagram. An answer
  still unconfirmed 12 s after message 2 last left is discarded; each
  verbatim resend restarts that span, which outlasts the client's longest
  retry schedule (5 × 2 s). The listening host also drops
  any message 1 among the last 1,024 it answered in the process, so a
  captured one replays at most once until that many others have been
  answered, and cannot hold the host against a real client's next dial. A
  message 1 carries no order either: one delayed from an abandoned dial can
  replace the answer to a newer dial that is not yet confirmed. The client
  behind that answer hears nothing more and must dial again.
- Handshake carriage (0x05, 0x06, 0x13, 0x14) is bare: it is not sealed and
  not ARQ-carried. A bare 0x05/0x06 after the client is confirmed is
  dropped.

Pinned by `noise-v1.json` (external IK vectors plus Lyte's transport
extension) and `retry-v1.json`.

## Transport sealing

The AEAD nonce is `chan u8 ‖ epoch u24 ‖ extendedCounter u64`. The
extended counter is rebuilt from the 16-bit envelope seq, SRTP-ROC style.
The receiver keeps a 64-deep replay window per channel and commits window
state only after the tag verifies. After eight consecutive refusals, replays
included, it also tries the next four forward wraps, so a long one-way gap
cannot kill a channel; the tag arbitrates, so a forgery never moves the
anchor. Rekey is
a pinned primitive: Noise REKEY plus an epoch increment, with the previous
epoch kept as a grace key. Wire v1 has no CTRL message that triggers it,
so no v1 end rekeys and every session runs at epoch 0.

Pinned by `noise-v1.json`.

## Pairing

A first connect runs Noise to the host static key the person was given,
then CPace (CPACE-X25519-SHA512) over the sealed ARQ CTRL stream, bound to the Noise
handshake hash and both statics. The host shows a 6-digit PIN; the client
submits exactly six ASCII digits (`PairingPin.normalize` strips spaces and
hyphens and refuses every other digit form). Messages: 0x0B share A, 0x0C
share B + tag, 0x0D confirm, 0x0E reject. Success pins both statics; later
connects are plain Noise IK. Hosts admit unpaired clients unless started
with `--require-paired` (see [operator steps](OPERATIONS.md#pairing-a-client)).
`lyte-host pair` also shows the host's address, port, static key and PIN as
one line, which never travels on the wire:

```text
lyte://pair?host=<IPv4>&port=<port>&key=<static key, base64url, 43 digits>&pin=<six digits>
```

Each field appears exactly once, in any order, with nothing else
(`PairingLink`). A host that is not pairing ignores pairing messages.
The native client retains its key across dials. The browser supplies a
new client key on each dial, including a reconnect.

Pinned by `pairing-v1.json` (draft-irtf-cfrg-cpace-21 vectors, pinned runs,
the message codecs).

## Capabilities

In a streaming session each side's first ARQ message is a capability
declaration (0x0F): a deterministic-CBOR map. The agreed set is the
intersection, computed the same way on both ends; there is no accept round.
Unknown keys are ignored and preserved, and survive intersection only when
both sides declare byte-equal values.

| Key | Name | Type / intersect | Gates |
|---|---|---|---|
| 1 | wireMinor (required) | u16, min | — |
| 2 | videoCodecs (required) | id list, ∩ (1 = HEVC) | — |
| 3 | chromaModes (required) | id list, ∩ (1 = 4:2:0, 2 = 4:4:4) | chroma posture |
| 4 | idleSilence | bool, AND | idle-mode video (dormant, see [lifecycle](#session-lifecycle)) |
| 5 | featureChannels | id list, ∩ (1 clipboard, 2 files, 3 printing) | — |
| 6 | audioExpress | bool, AND | — |
| 7 | resume | bool, AND | — |
| 8 | maxDatagramBytes | u32 ≥ 1152, min; the one renegotiable key (0x11/0x12) | datagram ceiling |
| 9 | hostAudioRouting | flag | 0x18/0x19 |
| 10 | clipboardText | flag | 0x1A/0x1B |
| 11 | bulkTransfer | flag | chan 8, 0x1C–0x21 |
| 12 | clipboardImages | flag (image gate is 10 ∧ 12) | 0x22 |
| 13 | cursorShape | flag | 0x24 |
| 14 | audioStreamOff | flag | routing mode 0x04 |
| 15 | audioQuietPosture | flag | 0x25 |
| 16 | videoQuietPosture | flag | 0x26 |
| 17 | idleFeedback | flag | the chan-3 report cadence on a still stream |

Keys 9–17 are "flags": a canonical `key: true` entry carried as an unknown
entry of the v1 set, so `capabilities-v1.json` never moves.

Pinned by `capabilities-v1.json` (keys 1–8, the CBOR profile, the
intersection algebra) and the spine pins in `control-v1.json` (9),
`clipboard-v1.json` (10), `bulk-v1.json` (11), `clipboard-images-v1.json`
(12), `cursor-v1.json` (13), `audio-stream-off-v1.json` (14),
`postures-v1.json` (15, 16) and `idle-feedback-v1.json` (17); `control-v1.json` also pins routing mode
0x04 and the reserved 0x03.

## CTRL message registry

Every CTRL payload starts with a type byte. "ARQ" means the message rides
the reliable ordered stream; "bare" means a datagram outside ARQ (sealed
after the handshake unless noted).

| Type | Message | Direction | Carriage | Vector file |
|---|---|---|---|---|
| 0x00 | invalid (never assigned) | — | — | — |
| 0x01 | ClockBeacon | host → client | bare, 1 Hz, and faster to probe a silent path | `beacon-v1.json` |
| 0x02 | BeaconEcho | client → host | bare | `beacon-v1.json` |
| 0x03 | PathChallenge | host → client | bare, on the probed tuple | `session-v1.json` |
| 0x04 | PathResponse | client → host | bare | `session-v1.json` |
| 0x05 | Noise IK message 1 | client → host | bare, unsealed | `noise-v1.json` |
| 0x06 | Noise IK message 2 | host → client | bare, unsealed | `noise-v1.json` |
| 0x07 | ARQ data segment | both | ARQ frame | `arq-v1.json` |
| 0x08 | ARQ ACK | both | ARQ frame (itself exempt) | `arq-v1.json` |
| 0x09 | ModeTransition (ACTIVE/IDLE) | host → client | ARQ | `lifecycle-v1.json` |
| 0x0A | SessionTeardown | both | ARQ | `lifecycle-v1.json` |
| 0x0B–0x0E | Pairing share A, share B, confirm, reject | both | ARQ | `pairing-v1.json` |
| 0x0F | CapabilityDeclaration | both | ARQ, first message | `capabilities-v1.json` |
| 0x10 | IdrRequest | client → host | bare | `session-v1.json` |
| 0x11 | CapabilityUpdate | host → client | ARQ; not sent by the v1 host | `capabilities-v1.json` |
| 0x12 | CapabilityUpdateAck | client → host | ARQ; a v1 host drops it as unsolicited | `capabilities-v1.json` |
| 0x13 | RetryChallenge | host → client | bare, unsealed | `retry-v1.json` |
| 0x14 | RetryHandshake1 | client → host | bare, unsealed | `retry-v1.json` |
| 0x15 | IdleFrame | host → client | CTRL ARQ one-shot group; not sent by the v1 host | `control-v1.json` |
| 0x16 | InputEvent | client → host | ARQ | `control-v1.json`, `input-coordinates-v1.json` |
| 0x17 | InputEcho | host → client | ARQ | `control-v1.json` |
| 0x18 | AudioRoutingRequest | client → host | ARQ, key 9 | `control-v1.json` |
| 0x19 | AudioRoutingStatus | host → client | ARQ, key 9 | `control-v1.json` |
| 0x1A | ClipboardSet | client → host | ARQ, key 10 | `clipboard-v1.json` |
| 0x1B | ClipboardAnnounce | host → client | ARQ, key 10 | `clipboard-v1.json` |
| 0x1C–0x21 | Bulk offer, accept, chunk, ack, complete, abort | both | chan 8 ARQ, key 11 | `bulk-v1.json` |
| 0x22 | ClipboardImageCargo | both | chan 8 ARQ, keys 10 ∧ 12 | `clipboard-images-v1.json` |
| 0x23 | RepairRefusal | host → client | bare | `repair-refusal-v1.json` |
| 0x24 | CursorShape | host → client | ARQ, key 13 | `cursor-v1.json` |
| 0x25 | AudioTrackState | host → client | ARQ, key 15 | `postures-v1.json` |
| 0x26 | VideoPostureState | host → client | ARQ, key 16 | `postures-v1.json` |

An unknown CTRL type is skipped (bare) or counted and dropped (ARQ), so a
new host-to-client message degrades to "not supported" on an older client.
Source: `LyteWire/Control/CtrlMessage.swift`.

## Reliable delivery (ARQ)

A reliable-channel payload that starts with 0x07 or 0x08 is a sequence of
ARQ frames; an ACK can ride ahead of fresh segments in one datagram.
Sequencing is per group: group 0 is the channel's ordered stream, non-zero
groups are independent one-shot messages allocated by the endpoint
(`ArqEndpoint.sendOneShot`); no v1 end sends one, and receivers accept
them. Segments are retransmitted byte-identical in fresh datagrams (fresh
seq, fresh nonce). An ACK describes at most 256 segments past its
cumulative point, which is also the widest receive window; a sender never
exceeds the peer's window. A sender bounds each group's queue locally
(LyteWire: 32,512 segments, a memory bound, not wire contract); past it
`send` throws `ArqSendError.queueFull`, which every shell treats as
backpressure, not as a fatal error.

A reassembled message is at most 262,144 bytes. The ceiling is not
negotiated, so both ends share it. A message past it poisons its group:
a one-shot group is dropped, and a poisoned ordered stream can never
deliver in order again, so the endpoint reports it
(`.orderedStreamPoisoned`). Either end that
sees its peer poison CTRL or chan 8 ends the session with a `shuttingDown`
teardown; the macOS client then re-dials. Each open one-shot receive group
reserves a whole message (262,144 bytes) of a 1 MiB receive budget: a
segment that would open a group whose reservation does not fit is refused
unacknowledged, and an admitted group is never refused. A group given up
(poisoned or expired) closes at the cumulative point it reached, so late
retransmits are acknowledged truthfully and never reopen it. One-shot ids
come around after 65,535, so a sender never has two unacknowledged ones
8,192 or more ids apart (`sendOneShot` throws `queueFull`), and a receiver
remembers a closed group until the ids half the space later close.

Pinned by `arq-v1.json`.

## Session lifecycle

- Wire modes are ACTIVE and IDLE (0x09). FROZEN and RECOVERY are local
  path-loss overlays and never appear on the wire. IDLE is dormant in v1:
  it follows a final frame sent reliably (0x15), which the host never sends.
  The host sharpens a still picture with ordinary video frames, stays
  ACTIVE, and never sends mode IDLE.
- Teardown (0x0A) carries `takenOver` (0x01) or `shuttingDown` (0x02). The
  macOS client roams (re-dials) on `shuttingDown` and ends the window on
  `takenOver`.
- Liveness: 30 s without authenticated peer evidence ends a session; the
  timeout sends nothing. When blackout (FROZEN) starts is each end's own
  policy (`SessionStateMachine`), not wire contract.
- Path migration: a datagram from a new tuple carrying the connection-id
  TLV draws a PathChallenge (0x03) after it unseals; a matching
  PathResponse (0x04) promotes the tuple, and video restarts from an IDR.
  An unanswered challenge is sent again every 200 ms for 1 s, never past
  three times the bytes the tuple has sent.
  The previous primary stays the fallback for 3 s: a datagram from it
  takes the path back only when its authenticated channel seq is newer
  than the newest the new primary delivered on that channel, so a
  straggler cannot flip the path, and a return does not renew the window.

Pinned by `lifecycle-v1.json` and `session-v1.json`.

## Clock and feedback

The host sends a ClockBeacon every second, and every 50 ms while the path
is silent: from 100 ms after a media send nothing has answered, and all
through a freeze (`SessionPathProbe`). Any echo of one proves the path, so a
lost frame does not freeze a live session and a freeze ends soon after the
path returns. The client echoes every beacon, and
`ClientHostClock` (`LyteClientSession`) fits offset and skew from the four
timestamps; it drops implausible samples and clamps the fitted skew, so a
frozen or lying host clock cannot derail the fit. The host measures
round-trip time from its own record of each beacon's send time, never from
the echoed copy. The client sends a feedback report on chan 3 every
25–50 ms: per-channel counters, per-packet arrival dispersion (kernel
monotonic stamps) and up to six NACK entries. Under key 17 a host counts
its blackout bar only from its first media send no report has answered,
so the client skips a beat that has nothing new (no arrival, no counter
change, no NACK) and sends a heartbeat every 2 s instead; any arrival is
reported on the next beat and repeated 80 ms and 200 ms later, so two
lost reports cannot leave a send unanswered. The host's `RateEstimator`
prices the path from these reports; there is no client-side rate control.

Pinned by `beacon-v1.json`.

## Media

- **Video:** HEVC access units, 4:2:0 or 4:4:4 (key 3, fixed per session;
  changing chroma means reconnecting), BT.709 limited range. One frame per
  FEC group; lost shards beyond parity draw a NACK or an IdrRequest, and
  the host may answer with a RepairRefusal (0x23) instead of a late repair.
  When motion stops, the host may re-encode the same picture for up to
  about 4 s until it is sharp; these are ordinary P frames with their own
  ids. After that a still screen sends a keepalive re-encode about once a
  second, and less often under an announced quiet posture (0x26).
- **Audio:** Opus, 5 ms packets, hard CBR, RS 4+2 groups on chan 1. The
  host may gate transmission during announced silence (0x25) and replays a
  pre-roll ring on wake.
- **Cursor:** shape and hotspot as metadata (0x24), BGRA with sides ≤ 256
  and area ≤ 16,384 px (65,536 B); a larger crop is suppressed.

Pinned by `video-v1.json` + `video-corpus-v1/`, `postures-v1.json`,
`cursor-v1.json`; the audio interior composes the envelope and FEC formats
and is pinned by hand-built bytes in `AudioInteriorTests`.

## Features

| Feature | Messages | Channel | Key | Record |
|---|---|---|---|---|
| Input | 0x16 / 0x17, lastInputSeq TLV | CTRL | always | — |
| Host audio routing | 0x18 / 0x19 | CTRL | 9 (mode 0x04 needs 14) | — |
| Clipboard text | 0x1A / 0x1B | CTRL | 10 | [clipboard](decisions/20260722-231500-lyte-clipboard.md) |
| File transfer | 0x1C–0x21 | 8 | 11 | [bulk channel](decisions/20260728-053300-lyte-bulk-channel.md) |
| Clipboard images | 0x22 + a bulk transfer | 8 | 10 ∧ 12 | [clipboard](decisions/20260722-231500-lyte-clipboard.md) |

InputEvent pointer coordinates and scroll deltas are f64 and must be
finite: a NaN or ±Inf coordinate rejects the event
(`input-coordinates-v1.json`). Finite values of any magnitude decode;
bounding them to the screen is the host injector's job.

Bulk transfers are chunked, resumable across sessions and credit-driven;
the sender reads at most 128 unconfirmed chunks ahead, and the receive
window is clamped to 256 chunks.

## Versioning and vectors

- Wire major version 1 rides in the first handshake payload byte; wire
  minor rides in capability key 1.
- `Wire/Vectors/*.json` files are append-only contracts. The macOS gate
  fails if a committed vector file is modified, deleted, renamed or
  retyped; new files and README prose may be added. Changed semantics need
  a new versioned file and a wire-version decision.
- Every committed file is byte-for-byte its builder's output in
  `LyteWireVectorGen` (authoring rules:
  [Wire/Vectors/README.md](../Wire/Vectors/README.md)).
- The same vectors verify byte-for-byte on macOS, Linux (pup) and
  wasm32-wasip1 (`Wire/Scripts/wasm-test.sh`).
- A banked set of wire-v2 changes is recorded in the
  [wire-v2 study](history/20260728-175200-lyte-wire-v2-study.md); none is
  scheduled.
