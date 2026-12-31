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

All of them rest on Lean's three standard axioms only; the script fails otherwise.

## What is assumed

- **The cryptography.** A sealed datagram opens under the one counter it was sealed
  at, and a forgery under none. Noise, ChaCha20-Poly1305, and CPace are not modeled.
- **No rekeying.** Wire v1 never rekeys, so the previous-epoch key is left out.
- **Honest ends, for delivery.** Every accepted datagram comes from the peer, by
  `accepted_is_authentic`, and the peer runs this code. A message over the size
  limit, which `send` refuses, is not modeled.
- **Only the ordered stream.** One-shot groups are not modeled. Neither is time in
  reliable delivery: that a resend timer fires soon enough is tested, not proved.
- **For freezing,** whole microseconds, and an answer that comes while its beacon is
  still among the 32 the host remembers: about 1.6 s while it probes.
- **For paths,** that nobody guesses a random 64-bit token, and that a channel's
  sequence numbers in question lie within 32,767 of each other.
- **For finding the host,** that the driver answers every scan and dial, and ports and
  identities are left out of the model.
- **No time.** That a timer always fires soon enough is tested, not proved. A group
  the receiver gives up is never delivered or acknowledged, and its sender is not told.
- **One-shots sent by `sendOneShot(message:now:)`.** Ids a caller picks for itself are
  not modeled.
- **The stream and one-shots apart.** Each is proved alone. That they do not disturb
  each other in one endpoint is checked by the traces, which mix them.
- **Fewer than 2^64 datagrams per channel.** Counters are natural numbers here and
  `UInt64` in Swift.

## Does the Swift agree?

@@TAIL@@
