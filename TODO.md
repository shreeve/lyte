# TODO — deferred work

Deferred, unfinished work only ([AGENTS.md](AGENTS.md)). Current work and
live state: [HANDOFF.md](HANDOFF.md).

## Security and pairing

- **Enforce pairing (owner: before 1.0).** The standing conf does not pass
  `--require-paired`, so any client that knows the host's public key gets a
  full session. Wanted: require-paired by default. Coordinate this change
  with browser identity below.
- **Password-free sudo on pup.** The host now runs a root-owned binary
  with root-owned knobs, but pup's seat user has `NOPASSWD: ALL`, so any
  code running as that user is root anyway. Narrow it (for example to
  `systemctl restart lyte-host` and the deploy's `install`/`ln`/`mv` under
  `/usr/local/lib/lyte`) or require a password before 1.0 (owner).
- **Helper registration residual (Mac).** Before `SMAppService`
  registration the app validates the embedded `lyte-helperd` against its
  own designated requirement
  ([MACOS-SIGNING](docs/MACOS-SIGNING.md#registration)), but same-user code
  that can sign with the owner's development identity (which signs without
  a prompt) still passes, and a window remains between validation and
  `register()`. A root-owned install under `/Applications` closes both.
- **Noise message-1 freshness (wire-v2 decision).** A captured message 1
  replayed in a later host run can open one unconfirmed handshake per run —
  a delay for a dialing client, not a lockout. A timestamp in the message-1
  payload retires it.
  Within one run, a message 1 delayed from an abandoned dial can replace
  the answer to a newer, unconfirmed one, and that client must dial again
  ([`Setup.lean`](lean/Lyte/Setup.lean)). Keeping the replaced session's
  keys for a moment would fix that part without a wire change.
- **Noise u64 send counter.** The send side keeps a u16 seq API, so a
  forward jump of more than half the space cannot be told from a backwards
  seal. Move seq allocation into the transport and widen the counter.

## Host

- **Wayland clipboard leaf (blocked on GNOME).** The host clipboard still
  needs the Mutter RemoteDesktop session bus (`MutterClipboardLeaf`); pup's
  GNOME 50.1 offers no data-control protocol and the portal Clipboard
  cannot start headless. Unlock conditions:
  [record](docs/decisions/20260807-015743-wayland-clipboard-gnome-blocker.md).
- **VAAPI `MaxFrameSize`.** The HRD buffer is bounded by the protectable
  ceiling; `VAEncMiscParameterTypeMaxFrameSize` can trigger multi-pass
  encodes and is unproven on iHD. Tune live.
- **The original default sink can be Lyte's own.** Muting the host records
  the default sink to restore, and on pup that record names
  `lyte-audio-sink` itself, so a restore brings back no real output and
  leaves the choice to WirePlumber. Never record Lyte's own sink as the
  original. Reproduce it first: a mute that starts while it is the default.

- **One session lock.** `SessionWire` guards `Session` and the outbox with
  one priority-inheriting lock. Direction: a single-owner sender thread
  that alone touches `Session`, with capture, audio and shell work posted
  through mailboxes.
- **Prove the rate control.** `RateEstimator` is down to one verdict on
  loss, one clock for a standing queue, and one memory of the rate before a
  fall. Prove of it in `lean/`, under stated assumptions about the network:
  the rate climbs back within a bounded time when delay is flat and repair
  is coping; a standing queue cuts it within a bounded time; jitter and
  clumps within a stated bound never cut it; and it stays between the floor
  and the ceiling.
- **Clumps with heavy jitter.** With 20 ms of jitter on top of an access
  point's 8 ms clumps, a fast link still falls about ten times in 30 s and a
  20 Mbps link still settles near 33 (`PathRateGateTests`, the two "0–20 ms
  jitter" rows). A report then ends inside most frames, and late shards
  count as lost. Record one on pup's Wi-Fi before tuning for it.
- **The encoder follows a recovery late.** After a squeeze the rate is back
  in about a second, and the encoder 10 to 20 s later: `EncoderVbvPolicy`
  loosens to the lowest ceiling of a 10 s window that opens with the first
  step of the climb, then needs a second window to restore.
- **Repair budget.** The client asks for a lost shard while the frame is
  under 250 ms old, but the host repairs only within about 75 ms of sending
  it, so most asks are refused: 178 of 201 in pup's log from September to
  December 2026, over 40 frames. Each refusal costs about a round trip
  before the keyframe. Measure whether later repairs still beat a keyframe,
  then give both ends one limit.

## Client

- **Try a real helper update (before a release whose helper changed).** #274 registers a
  replaced helper on the first launch, and only its tests have shown it.
  The app replaces the helper only when its code hash differs, so the trial
  needs a local build whose `lyte-helperd` changed, signed with the release
  identity ([signing](docs/MACOS-SIGNING.md)). Compare the two `CDHash`
  values first. Swap it in, open Lyte once, and connect: the helper must run
  and `awdl0` must be down, with no second launch and no new approval.
- **Confirm the wake target live.** The jitter buffer now ignores the
  first hard cap's worth of packet numbers after a wake (the pre-roll burst
  Wi-Fi may land in several aggregates), which kept a unit trace at the
  floor where it rose to 13. The live reads on 2026-09-28 had 8–41 ms of
  path jitter, which saturated the target for `main` and this client
  alike; repeat the two-wake `wire-view --audio` read on a calm path and
  expect the target to stay near 5 through a wake.
- **Pairing sheet for an already-paired key.** A typed address that no
  pin knows asks "Which host is at …?" before offering pairing; the
  pairing sheet could instead offer Connect when the pasted key is
  already paired.

## Wire

- **Unknown teardown reasons (wire v2).** An unknown
  `SessionTeardownReason` fails the whole 0x0A decode
  (`lifecycle-v1.json` pins the refusal), so an older client ignores a
  newer host's teardown and waits out the 30 s liveness timeout. In a new
  vector file, decode an unknown reason as `shuttingDown`.
- **One-shots the receiver gives up.** A receiver drops an incomplete
  one-shot after 30 s and never tells the sender, which resends it for good
  and, 8,191 ids later, refuses new ones. Nothing ships one-shots yet;
  decide how a give-up is reported before anything does.

## Browser

- **Persistent pairing.** `BrowserControlSession` creates a new identity
  on every dial. Define browser storage, origin trust, forget/revoke and
  private browsing behavior before making pairing mandatory. Test reload
  and reconnect against a host requiring pairing. Keep PINs out of served
  configuration for real deployments.
- **Daily-driver browser client.** The viewer streams a real host
  through a Janus relay ([BROWSER.md](docs/BROWSER.md#live-setup-janus-relay)),
  proven live by hand. Remaining:
  - Protocol work and rendering in a worker with `OffscreenCanvas`
    (everything runs on the page's main thread today).
  - A smaller module: the WASM is about 78 MB before `wasm-opt`.
  - Audio accelerate and loss concealment in the page. `AudioAccelerator`
    lives in `LyteTransport` with Foundation, so the browser has no WSOLA;
    WebCodecs has no Opus PLC, so a concealed packet decays to silence.
  - Viewer clipboard, fullscreen, Keyboard Lock and Pointer Lock.
  - A gate that drives the viewer in Chrome against a real host or relay.
  - Safari, and product composition (`LyteBrowserApp`). Do not scaffold
    empty `Applications/` stubs before composition earns them.
  - Simplify site provisioning. Janus configures fixed UDP targets in
    the Caddyfile. `GET /1.0/webtransport` exposes counters only.
    Evaluate generating a site fragment before proposing an API change.
- **Browser underrun books.** The page's worklet ring
  (`Browser/Page/audio-ring-worklet.js`) books every silent frame as
  underrun, including before the first audio and under an announced
  quiet (0x25); the native player ring books neither. Carry the shared
  `ClientControlSession.hostAnnouncedAudioQuiet` through the bridge and
  post it to the worklet, which stops booking until its next write.

## Gates

- **Enforce the gates.** No hosted CI runs them, so "always green" rests
  on whoever lands a PR running `Scripts/CI/test-all-macos.sh` and
  `test-all-pup.sh` by hand. A self-hosted runner on pup (Linux leg) plus
  the owner's Mac (macOS leg), or a pre-merge hook, would make it a check.
- **Stale cross-package builds on pup.** Swift 6.1.2 on Linux did not
  recompile Browser after `ClientFeedbackReporter` (Client), which the
  browser core embeds by value, gained a stored property: the pup gate
  failed with garbage values until `swift package clean` in Browser. The
  gate cleans only when a manifest, pin or file list changes
  (`Scripts/lib/build-graph.sh`), so the same staleness could pass a
  broken tree. Clean a package whenever a package it depends on changed
  sources, or key the check on a hash of each dependency's `Sources/`.
- **A video-quality gate with a host encode leg.** The orphaned corpus
  pipeline (`corpus-gen`, `corpus-gate`, `decode-probe`, the text goldens)
  was deleted in `23d329c`; recover it from `23d329c^` if a gate that
  encodes on the host and scores on the client is rebuilt.
- **netem reordering (owner decision).** `Scripts/netem/port-netem.sh`
  applies `delay 20ms 10ms` with no rate or distribution, so netem reorders
  packets freely under jitter and the moderate SLO is judged against more
  reordering than real paths show. Keep it and say so, or add a rate or
  distribution that preserves order.

## Product

- **Managed remote access (proposal).** Review the
  [Director and Relay design](docs/REMOTE-ACCESS.md#open-decisions) before
  scheduling any service or protocol changes.
- **Reference rig decisions.** The owner decides whether to hide the
  seconds clock on pup for idle measurements (the September 29 snapshot
  recorded 8 kbps upstream and about 46 kbps downstream, with clock
  damage preventing quiet video) and whether to evaluate two
  parity shards for a single data shard. Keep the current FEC policy
  until there is a ruling and fresh evidence.
- **Posture refinements:** an Opus DTX warm rung, DSP fades, and the 2–5 s
  instant-replay ring remain demand-gated. The video cushion stays
  automatic under the Conductor; it is not deferred UI work.
- **Conductor floor-based stretch.** A variant that stretches when every
  part in the window holds less than the floor reserve measured 0 % late
  frames at every tested skew and jitter, at about half a beat of extra cue
  under positive skew; it fails `testEveryFreshFramePresentsOnTheBeatGrid`.
  Owner decision.
- **Printing:** receive a host print job as PDF and hand it to the client's
  native print flow, with its own negotiated capability and consent.
- **Native role shells:** the macOS host role, then Windows host and
  client and Linux client shells, around the shared sans-IO cores.
