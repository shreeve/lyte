# Architecture

This page describes the current code: packages, targets, dependency
direction, per-role data flow, thread ownership, and where each concept
lives. The rules that keep it this way are in [AGENTS.md](../AGENTS.md);
the wire contract is in [PROTOCOL.md](PROTOCOL.md).

## Packages

Six SwiftPM packages (tools version 6.0), each with its own manifest and
suites. Siblings are referenced by relative path, so a checkout keeps them
side by side; Common's suite holds the repository lints, which read every
package's sources.

| Package | Directory | Role |
|---|---|---|
| `LyteCommon` | `Common/` | Shared sans-IO policy, shared OS adapters, pinned Opus, shared test equipment |
| `LyteWire` | `Wire/` | The protocol: codecs, crypto, FEC, ARQ, state machines, frozen vectors |
| `LyteHost` | `Host/` | Host role: pure host policy, session execution, Linux capture/encode/input leaves |
| `Lyte` | `Client/` | Client role: pure client policy, sans-IO initiator, macOS transport, app, CLI, helper |
| `LyteClientBrowser` | `Browser/` | Browser client: sans-IO browser core plus the JavaScriptKit bridge and page |
| `LyteSystemTests` | `SystemTests/` | Tests that compose the real client and host roles; no production code |

Dependency direction (arrows point at what is imported):

```text
Browser ──► Client ──► Wire ──► Common
   │  (tests only)       ▲
   └──► Host ────────────┘
SystemTests ──► Client, Host, Wire, Common      (tests only)
```

Client never depends on Host and Host never depends on Client. Only
`SystemTests` and the Browser test target compose both roles.

## Targets

**Common**

| Target | Kind | Owns |
|---|---|---|
| `LyteCore` | sans-IO | Conductor (`VideoBeatConductor`, `ScoreBeat`), renderer-handoff policy, `VideoDeliveryGauge`, Annex-B/HEVC bit helpers, `Sha256`, `Histogram`, `Deque`/`BoundedRing`, hex, `WireTos` |
| `LyteIO` | adapter | `SystemMonotonicClock`, `CBuffer` |
| `COpus` | C leaf | Opus 1.6.1, pinned source ([UPSTREAM.md](../Common/Sources/COpus/UPSTREAM.md)) |
| `LyteTestKit` | test kit | `RepositorySourceTree`, `SwiftSourceScanner`, the lints' equipment |

**Wire**

| Target | Kind | Owns |
|---|---|---|
| `LyteWire` | sans-IO | Envelope, channels, CTRL registry, FEC, ARQ, Noise, CPace pairing, the pairing link and key fingerprint, retry cookie, capabilities, lifecycle, beacon/feedback, video packetizer/assembler, audio framer/depacketizer, bulk and clipboard engines |
| `CNanorsWire` | C leaf | Reed-Solomon GF(2⁸) (nanors), reached only through `Fec/NanorsBackend.swift` |
| `LyteWireTestKit` | test kit | The vector-file loader (`FrozenVectorFile`, `WireVectors`), `SimNet`, `SplitMix64`, `SealedCtrlPeer`, `NoisePair`, ARQ and bulk-transfer harnesses |
| `LyteWireVectorGen` | test library | Every `Wire/Vectors/*.json` file's model and builder, in one `vectorFileBuilders` registry; test targets only |
| `LyteWireVectorGenTool` | CLI | `lyte-wire-vectorgen`: writes one builder's file |

**Host** (targets marked Linux build only on Linux)

| Target | Kind | Owns |
|---|---|---|
| `HostCore` | sans-IO | HEVC parameter-set and slice-header writers ("pens"), `Pacer`, kernel-pressure governor, `HostServiceLoop`, audio tripwire, `StillRefiner`, `PixelReadPacer`, quiet-video pacer, screen sampling cadence, `QrCode` |
| `HostSession` | sans-IO | Responder policy: `HandshakeAcceptor` (the process's handshake admission and its memory of answered message 1s) over `HandshakeGate` (rate limit, retry cookies), lifecycle lane, path validation |
| `HostWire` | sans-IO | `Session` (Noise responder, sealing, ARQ lanes, beacons), `VideoChannel` (packetize, FEC, repair store), `RateEstimator`, `SocketOutbox`, `VideoAdmissionGate`, encoder VBV/HRD policy, pairing responder, `PairingWindow` (when the host may pair), `PairingControl` and `PairingTerminal` (what `lyte-host pair` is told and shows), client keystore |
| `HostWireTestKit` | test kit | `HostSessionHarness` and `PeerBackedClient`: a shipping `Session` in virtual time for the gate tests and SystemTests |
| `HostIO` | adapter | `HostPaths` (XDG layout, legacy identity adoption), `SecretFile`, `HostLog` (in-process log rotation), `BulkFileStore`, `PairingDesk` and `PairingCommand` (the two ends of the pairing control socket) |
| `HostAudio` | policy | 5 ms hard-CBR Opus over `COpus` |
| `HostEye` | Linux | Direct Eye: DRM scanout import, GPU pixel fingerprint, NV12/AYUV EGL blit, VAAPI encoder seat, cursor plane |
| `CDRM` `CGBM` `CEGL` `CVA` `CPipeWire` `CDBus` | Linux module maps | System libraries |
| `CPipeWireAudio` `CNetIO` `CInputUinput` | Linux C leaves | Default-sink monitor capture; UDP sockets (`sendmmsg`/`recvmmsg`, TOS, timestamps); uinput devices |
| `lyte-host` | Linux exe | The host composition root (`HostApplication`): `HostListener` (the listening socket and the process's `HandshakeAcceptor`), `SessionWire` (a session's lock and threads), `DirectEyeLeg`, audio, input, clipboard, Avahi |
| `lyte-control-peer` | exe (macOS + Linux) | DRM-free `HostWire.Session` peer for the browser proof |
| `lyte-netio-check`, `lyte-pace-check`, `lyte-audio-check`, `lyte-uinput-check` | Linux exe | On-host verification harnesses |

**Client**

| Target | Kind | Owns |
|---|---|---|
| `LyteClientCore` | sans-IO | Client policy over `LyteCore` and `LyteWire`: `RoamingPolicy`, `RadioHoldPolicy`, `MacEvdevKeyMap`, `LinkHealthMeter`, `AudioJitterBuffer`, `SeqGapTracker`, `ChromaTier`, `HevcSpsChroma` |
| `LyteClientSession` | sans-IO | The initiator shared by native and browser shells: handshake and its retry schedules (`ClientHandshakeInitiator`), pairing, capabilities, lifecycle and the blackout-detector posture, the IDR episode and render gate (`ClientIdrRecovery`), NACK repair (`ClientNackPolicy`), feedback report content (`ClientFeedbackReporter`), the host-clock fit (`ClientHostClock`), beacon echo, exempt CTRL (`ClientExemptControl`: beacon, path challenge, repair refusal), carriage and conn-id books, clipboard/cursor/audio-routing/media-posture sessions |
| `LyteTransport` | macOS IO | `LyteUdpSession` (shell) and `LyteUdpSessionCore` (locked core), UDP endpoint, demux, ARQ endpoints, video pipeline, renderer handoff, audio receiver and player, input, the feedback cadence, the locks around the session's shared values (`HostClockModel`; the IDR episode and NACK book each in its own `Mutex` inside the core), pairing, discovery, pinned-host store, identity, stats formatter |
| `LyteCorpus` | diagnostic | The diagnostic benchmark's scoring: PSNR/SSIM (`CorpusGates`), GPU readback (`VideoQualityReadback`), the synthetic motion reference |
| `LyteUI` | AppKit shims | Control-strip policy, pasteboard sync, video layer view, menu-bar glyph |
| `LyteHelperProtocol` / `LyteHelperSecurity` | helper | XPC contract; code-requirement derivation |
| `LyteClientTestKit` | test kit | Client test equipment (`ScriptedHost`, `ClientCoreHarness`) |
| `Lyte` | app | SwiftUI app: `ConnectionModel`, windows, input capture, diagnostics |
| `lyte-cli` | exe | `wire-view` (dial and stream with stats) and `wire-pair` |
| `lyte-helperd` | exe | Root launchd helper that holds `awdl0` down while streaming |

**Browser**

| Target | Kind | Owns |
|---|---|---|
| `LyteClientBrowserCore` | sans-IO | `BrowserControlSession` over `LyteClientSession`, `BrowserVideoPlayout`, `BrowserAudioPlayout`, `BrowserInputQueue` |
| `LyteClientBrowser` | WASM exe | `BrowserBridge`: the `globalThis.lyteBrowser` JS↔WASM API (JavaScriptKit) |

Page JavaScript (`Browser/Page/`) owns WebTransport IO, WebCodecs decode,
WebGPU present, the AudioWorklet ring and DOM input. `Browser/Scripts/`
holds the build, serve and smoke harness and the WebTransport↔UDP sidecar.

## Data flow

### Host (Linux)

```text
KMS scanout ─► HostEye.EyePipeline ─► VAAPI HEVC (HostCore pens)
   60 Hz beat: import, GPU fingerprint, blit, encode (DirectEyeLeg)
        │ access unit
        ▼
SessionWire.sendFrame ─► packetize + RS-FEC (off the lock) ─► Pacer (seq + seal on release)
        ▲                                                        │
PipeWire monitor ─► HostAudio Opus 5 ms ─► AudioFramer (RS 4+2) ─┤
                                                                 ▼
                                   SocketOutbox ─► CNetIO sendmmsg (per-class TOS)
CNetIO recvmmsg ─► Session.receive: unseal, ARQ, feedback ─► RateEstimator,
                   input ─► uinput, clipboard ─► Mutter RD, files ─► HostIO
```

Capture is change-driven by pixels: on a 60 Hz beat the eye
fingerprints the scanout on the GPU, and unchanged pixels encode nothing, so
the frame rate runs from 0 fps (blank) to 60 fps (video). While anything
moves, every beat reads the pixels; on a still screen every sixth does, and
a page flip, a change, or client input restores every beat at once
(`PixelReadPacer`). The cursor is read on every beat. The scanned-out
buffer's identity only decides when to re-import, because a compositor may
redraw one buffer for minutes. A still screen is kept warm by re-encoding
the retained frame about once a second (less often under an announced quiet
video posture), and a demanded IDR on a still screen re-encodes that frame.
Rate changes are encoder directives applied on the next frame without a
reset or IDR. The encoder's HRD buffer is bounded so a frame at the rate
ceiling fits one FEC group, and pre-encode admission skips a changed frame
while queued video already holds its latency budget. Chroma is fixed when a
session's encoder opens; a 4:4:4 agreement that arrives later takes effect
at the next reconnect.

Without `--seconds`, `lyte-host --wire-listen` is a service: it
serves sessions in turn in one process. The listening socket and its
handshake acceptor (flood gate, cookie mode and answered message 1s span
every session), Avahi advertisement, uinput devices, clipboard leaf and the EGL/DRM context stay
up; each client gets a fresh `SessionWire`, `AudioWire` and encoder stream
(first frame an IDR), and the process ID stays the same across sessions. A
failed session or a display mode change exits the process and systemd
restarts it (`HostServiceLoop`). `--seconds N` serves one
session.

`lyte-host pair` is a second process that only talks to the running one. It
asks over a private Unix socket; the service's `PairingDesk` opens a
`PairingWindow` and answers with the PIN and what the link needs. The
connection is the window's lease, so closing it in any way ends the window.

### Client (macOS)

```text
UdpReceiveEndpoint (receive thread, SO_TIMESTAMP_MONOTONIC)
  └─► ReceiveDemux: Envelope.openDatagram (decode + unseal)
        ├─ chan 0/8 ─► ReliableCtrlEndpoint (ARQ) ─► LyteClientSession decisions
        ├─ chan 0   ─► ClientExemptControl: beacon echo, PathResponse, repair refusal
        ├─ chan 2   ─► LyteVideoPipeline: VideoAssembler ─► NACK book / IDR episode
        │                 └─► sampleQueue: CMSampleBuffer ─► VideoRendererHandoff
        │                       (VideoBeatConductor schedules on the submitting thread)
        │                       └─► delivery queue ─► AVSampleBufferVideoRenderer
        └─ chan 1   ─► AudioReceiver (depacketize, jitter buffer)
                          └─► LyteAudioPlayer pump ─► SPSC ring ─► AVAudioEngine
TransportSender ─► feedback (chan 3), beacon echoes, input, IDR requests, ARQ
```

### Browser

```text
Viewer: Chrome WebTransport ◄─► Janus webtransport ◄─► UDP lyte-host
Proof:  Chrome WebTransport ◄─► lyte-wt-sidecar    ◄─► UDP lyte-control-peer
page: session-pump.js ─► lyteBrowser.controlIngestBatch ─► BrowserControlSession
      ─► BrowserVideoPlayout (assemble, Conductor) ─► mediaTakeAnnexB ─► WebCodecs ─► WebGPU
      ─► BrowserAudioPlayout (AudioJitterBuffer) ─► audioPull ─► WebCodecs Opus ─► AudioWorklet ring
      DOM input ─► controlSendInput ─► sealed CTRL
```

Both paths carry one Lyte datagram per WebTransport datagram. Noise
terminates in the WASM initiator and the UDP peer. The page loads its
target and host key from the serving origin. Each browser session generates
a new client key. See [BROWSER.md](BROWSER.md#viewer) for the limits of
this trust model. The [remote access proposal](REMOTE-ACCESS.md) is outside
the current package graph.

## Thread and queue ownership

| Where | Owner | Notes |
|---|---|---|
| Host `SessionWire` | one priority-inheriting mutex (`PriorityInheritingLock`) over `Session` and the outbox | Pacer insertion, release (chan-2 seq and seal) and flush keep one order; a preempted default-priority holder runs at the waiting sender's priority |
| Host capture | `DirectEyeLeg` capture thread | Calls `sendFrame`; reads one leg snapshot per pass; sleeps to the next 60 Hz beat unless an owed IDR or the session's end signals its eventfd |
| Host audio | 5 ms audio thread (SCHED_RR when granted) | Publishes into a mailbox; never waits on the session lock |
| Host sender | SCHED_RR sender thread | `ppoll` on its eventfd, the sockets and the next session timer; reads only the sockets that polled readable |
| Host janitor | service thread | Clipboard, bulk files, audio routing, pairing outcomes; sleeps until the session queues work, the D-Bus socket is readable, or 100 ms pass (10 ms during a clipboard transfer) |
| Client receive | `UdpReceiveEndpoint` thread | Decode, unseal and demux inline |
| Client core | `LyteUdpSessionCore` lock | ARQ, control decisions and books; callbacks run outside it, except that state and mode edges are delivered in decision order under a separate edge lock |
| Client video | `sampleQueue`, then the handoff's delivery queue | Sample build off the receive thread; renderer enqueue off the main thread |
| Client audio | pump timer thread + render callback | The render callback only reads the lock-free ring |
| Client UI | `@MainActor` | `ConnectionModel` and views; while any stream runs the app holds one latency-critical activity with idle display sleep disabled (`StreamActivity`) |
| Sans-IO targets | caller | Single-threaded values; time and randomness are injected |

## Where concepts live

| Concept | Owner |
|---|---|
| Wire bytes, registries, limits | `LyteWire` + [`Wire/Vectors/`](../Wire/Vectors/README.md) |
| Playout timing (the Conductor) | `LyteCore/VideoBeatConductor.swift`; decision record [Conductor](decisions/20260803-050422-metronome-playout-design.md) |
| Congestion control | `HostWire/RateEstimator.swift` (host decides; client reports on chan 3) |
| Send priority and pacing | `HostCore/Pacer.swift` (`PacerClass`) |
| Capture damage truth | `HostEye/EyePipeline.swift` (pixel fingerprint); record [pixel observation](decisions/20260805-084033-direct-eye-pixel-observation.md) |
| Color | BT.709 limited range: `HostEye/EyeGL.swift` blit, VUI in `HostCore/HevcParameterSets.swift` |
| Sharpening a still picture | `HostCore/StillRefiner.swift` |
| Which beats read the pixels | `HostCore/PixelReadPacer.swift` |
| Host session loop | `HostCore/HostServiceLoop.swift`, `lyte-host/HostApplication.swift` |
| Host paths and identity | `HostIO/HostPaths.swift`; runbook in [OPERATIONS.md](OPERATIONS.md) |
| Client initiator | `LyteClientSession` (native and browser) |
| Connect and roaming dials | `LyteClientCore/RoamingPolicy.swift`, `Lyte/ConnectionModel+Roaming.swift`; typed addresses in `Lyte/ConnectAddress.swift`; pairing links in `Lyte/PairingTarget.swift` |
| Input forwarding | `Lyte/InputForwardingPolicy.swift` (⌘-letter as Ctrl, held-key release, lone-Super suppression); local shortcuts in `Lyte/LyteInputCapture.swift` |
| Pairing PIN | `LyteWire` `PairingPin.normalize` (exactly six ASCII digits) |
| Pairing link, key fingerprint | `LyteWire` `PairingLink`, `KeyFingerprint` |
| When a host may pair | `HostWire/PairingWindow.swift` |
| Sans-IO law | `Common/Tests/LyteTestKitTests/SansIOArchitectureTests.swift` |

## Hot paths

- **Host per frame:** fingerprint and blit on the GPU, VAAPI encode, one
  Annex-B walk, packetize into ≤ 1112 B shards and RS parity off the lock,
  pacer insertion under it; each pacer release takes the next chan-2 seq
  and seals, one quantum at a time, then `sendmmsg`.
- **Host per datagram in:** `recvmmsg` on each socket that polled
  readable, open (AEAD with the header as AAD), ARQ or feedback ingest, all
  under the session lock.
- **Client per datagram:** kernel stamp, envelope decode and unseal outside
  the demux lock, assembler insert under the pipeline lock.
- **Client per frame:** sample build on `sampleQueue`, Conductor schedule on
  that same submitting thread, renderer enqueue on the delivery queue.
- **Browser per burst:** one packed `Uint8Array` into WASM per batch; quiet
  ticks return `null`.
