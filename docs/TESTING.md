# Testing

Every gate in the repository, with the flags the gate scripts use. "Mac and
pup gates" in [AGENTS.md](../AGENTS.md) means
`Scripts/CI/test-all-macos.sh` and `Scripts/CI/test-all-pup.sh`, both
passing on the commit being landed. There is no hosted CI; the gates are
run by hand.

## Requirements

- **macOS:** full Git history and tags for app versioning, a
  [signing identity](MACOS-SIGNING.md), and full Xcode. Command Line Tools lack XCTest, so export
  `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer` (the gate
  defaults to `/Applications/Xcode.app`).
- **pup:** Swift 6.1.2 at `/usr/local/bin/swift` and the `LD_LIBRARY_PATH`
  shim described in [OPERATIONS.md](OPERATIONS.md#build-on-pup).
- **WebAssembly and page legs:** swiftly, Swift 6.3.3 and the
  `swift-6.3.3-RELEASE_wasm` SDK, `wasmtime` for the Wire leg, and Node
  for the page tests. The macOS gate fails without them unless
  `LYTE_GATE_ALLOW_SKIP=1`. Pins
  and install commands: `Scripts/lib/wasm-toolchain.sh`. On an Xcode 27
  Mac the pinned toolchain cannot compile against the macOS 27 SDK; the
  helper selects an older installed SDK or honors `SDKROOT`.
- **Browser smoke (optional):** Google Chrome, a GPU, Node 24 or 26,
  OpenSSL 3 on `PATH`, and network access for the sidecar's first `npm ci` of
  `rwebtransport` under `Browser/Harness/`.
- **Python analyzer tests:** Python 3.9 or later (the gate builds a venv
  in `.build/ci-python` from `Scripts/requirements.txt`: NumPy 2, the
  newest release the interpreter supports); set `LYTE_CI_PYTHON` to pick
  the interpreter.

## Package tests

Run from the repository root. These are the gate's exact commands; the gate
also runs `swift package resolve` first and `swift package clean` when the
package's build graph changed: its manifest, pins or file list, or the
manifest, pins or `Sources` file list of a package it depends on by path
(`Scripts/lib/build-graph.sh`). Adding a file cleans only that package and
its dependents.

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
swift test --package-path Common      --scratch-path Common/.build      -Xswiftc -warnings-as-errors
swift test --package-path Wire        --scratch-path Wire/.build        -Xswiftc -warnings-as-errors
swift test --package-path Host        --scratch-path Host/.build        -Xswiftc -warnings-as-errors
swift test --package-path Client      --scratch-path Client/.build      -Xswiftc -warnings-as-errors
swift test --package-path SystemTests --scratch-path SystemTests/.build -Xswiftc -warnings-as-errors
swift test --package-path Browser     --scratch-path Browser/.build     -Xswiftc -warnings-as-errors
```

Keep Client tests and cleans in `Client/.build`. Both `Scripts/build-cli.sh`
and `Scripts/make-app.sh` build in the repository's root `.build`.
Cleaning that directory deletes the local development bundle if present.

Which suites to run after a change: the changed package, Common (its lints
read every package's sources), and every package that depends on the
changed one: Common or Wire → all packages; Host or Client → SystemTests
and Browser.

Iterate with `--filter <TestClass>`. Environment knobs read by the suites:

| Variable | Effect |
|---|---|
| `LYTE_ARQ_TRIALS` | Seeded ARQ simulation trials (default 2,000; `25000` or more for the long form, which the pup gate runs in release) |
| `LYTE_ARQ_SEED` | Replay one ARQ simulation seed |
| `LYTE_BULK_SEED` | Run the lossy bulk-transfer test on this one seed instead of its three defaults |
| `LYTE_PATH_TABLE=1` | Print how a whole session settles on every simulated network in `PathRateGateTests` (SystemTests); `LYTE_PATH_ONLY` picks rows by name, `LYTE_PATH_SEED` another run, and `LYTE_PATH_TRACE=1` adds the rate, the encoder's output, the queue, and the estimator's counters. One seed proves little: compare two builds over many, pairing them by seed |
| `LYTE_HARDWARE_TESTS=1` | Run tests that use real machine hardware (today: the audio route-change test, which plays through the real output device); skipped otherwise. `LYTE_HARDWARE_TESTS=1 Scripts/CI/test-all-macos.sh` is the owner's-Mac leg |

### Test equipment

Gate tests drive the real engines through shared kits instead of per-file
fakes:

| Kit | Target | Use |
|---|---|---|
| `SealedCtrlPeer` | `LyteWireTestKit` | A role-agnostic sealed far end: handshake, per-channel seqs, ARQ, capability declaration, retry answers |
| `HostSessionHarness`, `PeerBackedClient` | `HostWireTestKit` (product for test targets only) | A shipping `HostWire.Session` with an outbox and virtual time |
| `ClientCoreHarness`, `CoreHarnessHost`, `ScriptedHost`, `ManualMicrosClock` | `LyteClientTestKit` | The real `LyteUdpSessionCore` without a socket, against a scripted or real host |
| `SimNet`, `SplitMix64` | `LyteWireTestKit` | Deterministic impairment; 64-bit seeded draws identical on every platform |

### What the suites contain

| Package | Test targets |
|---|---|
| Common | `LyteCoreTests`, `LyteIOTests`, `LyteTestKitTests` (the sans-IO lint and the single-owner ratchets), `COpusTests` |
| Wire | `LyteWireTests` — codecs, vector files, `VectorRegenerationTests`, ARQ/FEC/Noise/pairing simulations |
| Host | `HostCoreTests`, `HostSessionTests`, `HostWireTests` (session gates), `HostIOTests`, `HostAudioTests`, `HostLayoutTests` (the seeded `host.conf`); Linux only: `HostEyeTests`, `CNetIOTests`, `CPipeWireAudioTests` (against a silent PipeWire socket in a temp runtime dir, never the desktop's server), `LyteHostIntegrationTests` |
| Client | `LyteTransportTests`, `LyteClientSessionTests`, `LyteClientCoreTests`, `LyteCorpusTests` (benchmark scoring), `LyteAppTests` (app lifecycle under injected services), `LyteHelperTests`, `LyteCLITests` |
| SystemTests | `LyteClientHostTests` — the real client core and host session composed in one process, on the client and host test kits |
| Browser | `LyteClientBrowserCoreTests` — the browser core against an in-process `HostWire.Session`; page input rules, audio pull order and the viewer loop in `Browser/Tests/Page/page.test.mjs` (Node, not SwiftPM) |

### Repository lints (run inside the Common suite)

- `SansIOArchitectureTests`: import allowlists for every sans-IO target
  (`LyteCore`, `LyteClientCore`, `LyteClientSession`, `LyteWire`,
  `HostCore`, `HostSession`, `HostWire`, `LyteClientBrowserCore`),
  `Crypto` confined to `LyteWire/Crypto/`, `CNanorsWire` confined to
  `Fec/NanorsBackend.swift`, and a forbidden-token scan (Foundation IO,
  stdout, tasks and actors, locks, threads, OS clocks, and system
  randomness — including `random`/`shuffled` calls handed no generator).
- Single-owner ratchets (`LyteTestKitTests/SingleOwnerTests`, one table
  matched on scanner tokens, so comments, strings and longer names never
  trip it): every top-level type `LyteCore` and `LyteIO` declare (and
  `HostSession`, within Host) is declared nowhere else; the `ScreenSource`
  and `VideoSink` seams are declared once by their owners; the monotonic
  clock, SHA-256, the eye pipeline's constructors, scanout grabs, the host
  lifecycle machine, the handshake flood gate (only `HandshakeAcceptor`
  builds one), the plaintext test modes and each client control word's
  decoder are spelled only by their owners; ARQ carrier packing lives only
  in Wire. Two manifest rules read the evaluated package graph: only
  Browser's test targets depend on Host, and Client and Host never depend
  on each other.
- `LyteTestKitTests/RoleBoundaryTests`: client and host code import none
  of each other's modules (an import scan that attributes and qualifiers
  cannot evade), and no shipping target in any package imports XCTest, a
  `*TestKit` or `LyteWireVectorGen`.
- `COpusTests/COpusDeclarationRatchetTests`: libopus enters once, as
  Common's pinned `COpus` source leaf; no package manifest links a system
  Opus.

`ClientLayoutTests` (`LyteTransportTests`) holds the Client package to the
target grammar: every manifest target owns exactly `Sources/<Target>/`
(tests `Tests/<Target>Tests/`), and nothing else is a directory there.

## The macOS gate — `Scripts/CI/test-all-macos.sh`

In order:

1. **Frozen vectors.** Fails when any file under `Wire/Vectors/` other than
   a `README.md` (at any depth) is modified, deleted, renamed or retyped
   relative to
   `LYTE_GATE_BASE_SHA` (default: merge base with `origin/main`). New files
   are allowed; a base that is not a commit fails the gate.
   `LYTE_ALLOW_VECTOR_CHANGES=1` overrides, deliberately.
2. **Package tests** for Common, Wire, Host, Client, SystemTests and
   Browser, as above.
3. **WebAssembly legs:** `Browser/Scripts/build.sh`, then
   `Wire/Scripts/wasm-test.sh`.
4. **Browser page tests:** `node --test Browser/Tests/Page/page.test.mjs`.

   A leg whose toolchain (pinned Swift Wasm, `wasmtime`, Node) is missing
   fails the gate. `LYTE_GATE_ALLOW_SKIP=1` skips it instead; the gate
   then ends with `macOS gate PASSED WITH SKIPPED LEGS:` and the list. The
   last lines always name the toolchain legs that ran.
5. **Script tests:** `test-shell-assertions.sh` (every tracked `*.sh`
   parses, and none states a check as a bare `[[ … ]]`, `(( … ))` or
   `! cmd`, which macOS bash 3.2 never fails under `set -e`; tests use
   `Scripts/lib/assert.sh`), `test-build-graph.sh`, `test-gate-lock.sh`,
   `test-frozen-vectors.sh`, `test-benchmark-safety.sh`,
   `test-host-release-posture.sh`, `test-host-package-image.sh --self-test`,
   `test-host-installer.sh --self-test` (which also runs
   `test-host-deploy.sh`), `test-sign-dev.sh`, `test-setup-dev-signing.sh`,
   `test-install.sh` (the one-line installer against local disk images and
   fake `codesign`, `spctl` and `pgrep`; never `/Applications`).
6. **Python:** `test_analyze_app_benchmark.py`, `test_motion_preflight.py`,
   then `test-app-identity.sh`.
7. **Signed debug CLI:** `Scripts/build-cli.sh debug`,
   `codesign --verify --strict`, `test-hermetic-linkage.sh`.
8. **Signed interactive app** in release configuration into a temporary `.build/.lyte-ci-app.*`
   destination, assembled twice (the bundle version must increase), then
   `test-app-packaging.sh`, `codesign --verify --strict` on the app, the
   app binary and `lyte-helperd`, and `test-hermetic-linkage.sh`. The
   packaging check requires the release feed URL, the committed public key and
   the daily check.
9. **Signed diagnostic app** in that same temporary directory. The
   `--diagnostics` packaging check requires diagnostic entry points and
   rejects either updater key. Neither build replaces `.build/Lyte.app`
   or the installed copy. The gate does not notarize or publish a release.

The package suites inherit the environment, so
`LYTE_HARDWARE_TESTS=1 Scripts/CI/test-all-macos.sh` also runs the
hardware tests on a Mac with real devices (the owner's). The last lines
say whether they ran.

## The Lean gate — `Scripts/CI/test-lean.sh`

Required when a change touches `lean/` or the Swift it models, which
[`lean/README.md`](../lean/README.md) lists. It builds the proofs, re-checks
them with `leanchecker`, fails on any axiom past Lean's standard three, then
replays the models' traces through the real Swift (the `Lean…Tests` suites,
skipped in the other gates). Needs `brew install elan-init`.

## The pup gate — `Scripts/CI/test-all-pup.sh`

One ssh session to `LYTE_PUP_HOST` (default `pup`) fingerprints protected
state (step 1 below) before it writes anything, then takes an `flock` on
`~/src/lyte-gates/.deterministic.flock`, which then names the holder; a
second gate fails at once with that name, and a lock path that is a symlink
or not a regular file fails the gate untouched. The lock lives as long as the
session's processes, and the session terminates its whole process tree
when the local gate goes away, so an interrupted gate leaves nothing
running. Under the lock the local side mirrors Client, Common, Wire, Host and
Browser (without `.build`, `.serve` and `node_modules`), `Scripts/`,
`LICENSE` and `docs/THIRD-PARTY.md` (the host image carries both) to
`~/src/lyte-gates/deterministic/`, plus only the manifest and `Sources/`
of SystemTests (Common's lints scan them), then the
session:

1. Fingerprints protected state (`lyte_protected_state_fingerprint` in
   `Scripts/lib/pup-side.sh`, shared with the benchmarks):
   `~/.config/lyte/{noise_static.key,paired_clients}` and one `host.conf`
   (`/etc/lyte/` or the earlier `~/.config/lyte/`; required: a missing one
   fails the gate before any build), both `host.conf` locations, the
   pre-XDG copies and `/etc/lyte/lyte-host.conf` when present,
   `/etc/systemd/system/lyte-host.service`, and the
   `/usr/local/lib/lyte/lyte-host` and earlier `~/.local/bin/lyte-host`
   link targets. A file that exists but cannot be read fails the gate.
2. Package tests (`swift test -Xswiftc -warnings-as-errors`) for Common,
   Wire, Client, Host and Browser. Off macOS the Client manifest keeps only
   `LyteClientCore`, `LyteClientSession` and their suites, and Browser's
   only `LyteClientBrowserCore` and its suite (no JavaScriptKit). Each
   package is cleaned by the same per-package build-graph rule as on the
   Mac. Wire then runs again with `-c release` (optimized code; its suite
   uses no `@testable` import) and `LYTE_ARQ_TRIALS=25000`:
   about a minute to build cold, seconds to run.
3. Plain and release Host builds with `-warnings-as-errors`.
4. Stages a host image and runs `test-host-package-image.sh`,
   `test-host-installer.sh IMAGE` and `--self-test`, and
   `test-hermetic-linkage.sh`.
5. Checks `lyte-host` links no libav/libsw* library, and that `lyte-host`
   and `lyte-audio-check` are hermetic and carry the pinned Opus encoder.
6. Runs `lyte-netio-check` and `lyte-pace-check`.
7. Verifies the protected-state fingerprint is unchanged.

Every build and test run goes through pup's shared CPU pool as the Ripsaw job
`lyte:pup-gate`, an hour at most each, and is cancelled if the gate goes away.
The gate loads the machine, so run it when nobody is streaming from pup.

The pup gate never deploys or restarts the standing service. SystemTests
composes the macOS client and is not built on pup.

## WebAssembly

```sh
Wire/Scripts/wasm-test.sh     # the whole Wire suite on wasm32-unknown-wasip1 under wasmtime
Browser/Scripts/build.sh      # LyteClientBrowser.wasm + page staged in Browser/.serve/
```

## Browser smoke — `Browser/Scripts/smoke-chrome.sh`

Run separately from the two deterministic gates. On the reference Mac,
`/usr/bin/openssl` reports LibreSSL 3.3.6. The sidecar failed to load
its generated certificate with `TlsFail`. The same smoke passed with
Homebrew OpenSSL 3. With `openssl@3` installed, use a command-local path.

```sh
PATH="$(brew --prefix openssl@3)/bin:$PATH" Browser/Scripts/smoke-chrome.sh
```

The smoke always rebuilds, starts `lyte-control-peer
--emit-corpus` on a fresh loopback port (never 41151) behind
`lyte-wt-sidecar --udp-peer`, and drives headless Chrome through the
session proof. It passes when every line below is present (each PASS line continues with
its measurements):

```text
PASS  control-session/noise-pair-caps
PASS  control-session/clipboard-cap
PASS  control-session/teardown
PASS  control-session/feedback
PASS  frame-present/classify
PASS  frame-present/webcodecs
PASS  frame-present/webgpu
PASS  conductor-video/assemble
PASS  conductor-video/schedule
PASS  conductor-video/present
PASS  session-input/echo
PASS  clipboard/text-roundtrip
PASS  audio/depacketize
PASS  audio/webcodecs
PASS  audio-worklet/ring
PASS  interaction-shell/b6
```

The video legs are paced: the page ingests and decodes as datagrams
arrive and presents on `requestAnimationFrame`, each frame at its
Conductor beat.
`conductor-video/schedule` asserts that presented PTS sit on the beat grid
and that no frame was shown before its PTS; `conductor-video/present`
asserts at least five frames presented and at least three decoded ahead of
their beat and held until it. The log also prints a `sink={…}` counter
line and a `pacing` line (per frame: ms decoded and presented relative to
its PTS). Frame 0 always presents about 20–45 ms late (it anchors the score
with a one-beat cushion), and frame 1 is sometimes skipped as late; both are
the Conductor's laws working, not failures.

Environment: `LYTE_WT_RUNTIME` (`node`|`bun`), `LYTE_CHROME`,
`LYTE_CONTROL_PEER_PORT`, `LYTE_BROWSER_SMOKE_TIMEOUT_S`,
`LYTE_BROWSER_CONFIGURATION`. What the smoke does and does not prove is in
[BROWSER.md](BROWSER.md).

## Live benchmarks (pup)

These touch the owner's rig. Run them only when the owner allows a live
run, and read the safety rules in [OPERATIONS.md](OPERATIONS.md#safety)
first.

`Scripts/benchmark-app.sh [--no-build] [--seconds N] [--out DIR]
static|motion|quality-static|handshake-only|all` turns the one
`.build/Lyte.app` into a diagnostic build (`Scripts/make-app.sh
--diagnostics release`; only a bundle whose Info.plist carries
`LyteDiagnosticEntryPoints` obeys the benchmark and witness environment
below), launches it against the standing host, drives
`Scripts/motion-presenter.py` on pup's glass for motion legs, and judges the
run with `Scripts/analyze-app-benchmark.py`. On every exit — success,
failure or interrupt — the process that built the diagnostic bundle
restores the plain one with `Scripts/make-app.sh release`, and prints a
WARNING with that command if the restore fails. `all` builds once and runs
each leg in its own `--no-build` process. `--no-build` builds and restores
nothing, and refuses a bundle without the diagnostic entry points. The
benchmark takes the app-artifact lock and refuses to run while the owner's
interactive app is open. It also refuses unless the local Host, Wire and
Common sources match pup's mirror byte for byte, the deployed
`lyte-host` is the one built from them and is what the service runs, and
the service owns the benchmarked port. `handshake-only` restarts the
standing service (it needs passwordless `sudo -n` on pup) and requires the
protected-state fingerprint unchanged across the restart and at the end.

`Scripts/benchmark-netem.sh moderate` shapes one host→client flow with
`Scripts/netem/port-netem.sh` (20 ms delay, 10 ms jitter, 1 % loss) around
one `--no-build` motion leg, so it needs a diagnostic bundle first
(`Scripts/make-app.sh --diagnostics release`) and a plain rebuild after.
It judges the JSONL that leg names (`benchmark JSONL:`) against the
impairment SLOs (`analyze-app-benchmark.py --netem-profile`:
presentation-gap p99, decoded fps, renderer, audio continuity). See
[`Scripts/netem/README.md`](../Scripts/netem/README.md).

| Variable | Used by | Meaning |
|---|---|---|
| `LYTE_PUP_HOST` | both, pup gate | ssh host (default `pup`); `PUP` and `LYTE_BENCHMARK_PUP` are refused |
| `LYTE_BENCHMARK_HOST` | both | address the app dials (default `10.0.0.249`, pup's Wi-Fi leg, the interface its service advertises on; the address in use is in [HANDOFF.md](../HANDOFF.md)) |
| `LYTE_BENCHMARK_PORT` | both | UDP port `lyte-host.service` must own (app default 41151; netem requires it) |
| `LYTE_BENCHMARK_ALLOW_STANDING_PORT` | netem | `1` to impair the standing 41151 flow |
| `LYTE_BENCHMARK_SECONDS` | app | leg length (default 30) |
| `LYTE_BENCHMARK_OUT_DIR` | both | evidence root (default `.build/benchmarks`) |
| `LYTE_BENCHMARK_QUALITY_PROBE` | app | GPU-readback quality witness (default 1) |
| `LYTE_BENCHMARK_FREEZE_FRAME_ID` | app | frame held for `quality-static` (default 900) |
| `LYTE_BENCHMARK_CHROMA_TIER` | app | chroma tier the app requests |
| `LYTE_ENABLE_PIPELINE_WITNESS` | app | client per-frame JSONL witness |

## Adding a test

- Reproduce a bug with a test that fails before the fix.
- Test behavior. Do not pin source spellings, private member names or
  file lists; see [AGENTS.md](../AGENTS.md#change-discipline).
- New wire bytes go in a new vector file with a builder in
  `LyteWireVectorGen`, registered in `vectorFileBuilders`
  (`VectorRegenerationTests` fails on an unregistered file); see
  [Wire/Vectors/README.md](../Wire/Vectors/README.md).
