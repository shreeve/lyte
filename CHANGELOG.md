# Changelog

User-visible changes to the Lyte macOS app and the Linux host, newest
first. Each release's section is its GitHub release notes and the notes
Sparkle shows in the update window (docs/RELEASING.md).

## 0.7.4 — 2027-01-02

- **A Linux host does less when nothing is happening.** While connected, it
  woke about a thousand times a second to look for work, checked a still
  screen for changes 60 times a second, and compressed silence nobody would
  hear. It sleeps until there is something to do, and checks a still screen
  10 times a second. The first move, click, or key, or any motion, brings
  back 60 at once.

- **The Mac app works the same as 0.7.3.** To get the change above, update the
  Linux host from source.

## 0.7.3 — 2027-01-02

- **Pairing takes one command and one click.** On the Linux host, run
  `lyte-host pair`, even over SSH. It shows a link, a QR code, and a PIN.
  Open the link on your Mac, or paste it into Lyte, and choose Pair. The
  host keeps running, so nobody is cut off, and the link works once, for
  five minutes. The old `--pair` option is gone.

- **A host that requires pairing can pair new computers.** With
  `--require-paired`, an unpaired computer may connect only to pair, only
  while `lyte-host pair` is waiting, and sees nothing until it has. The
  option also works before the first computer is paired.

- **A new icon.** A beam of light comes down, turns the corner, and widens
  toward you, making an L. The menu bar wears the same mark.

- **Text stays sharp on a jittery network.** Packets that arrived late or
  out of order were counted as lost or as congestion, and the picture's
  bitrate fell to its floor and stayed there. They no longer cut it, and
  steady loss that Lyte repairs no longer stops the bitrate from climbing
  back.

- **The picture recovers sooner when a network gets better.** After a slow
  spell on a jittery network, Lyte finds the restored speed in about 3
  seconds instead of 16. A still screen no longer makes it guess too high
  and stutter when motion returns, and a longer route, as when a VPN
  connects, is no longer mistaken for congestion.

- **Less lag on a slow or crowded Wi-Fi link.** Wi-Fi delivers packets in
  clumps, and a clump made a slow link look fast. Lyte kept sending more
  than the link could carry, and the picture fell behind your mouse. The
  bitrate settles at what the link carries.

- **Text sharpens when the screen stops moving.** On a slow link, a page
  stayed blurry long after you stopped scrolling or opened it. It sharpens
  over the next two to four seconds, sooner on a faster link. It stops as
  soon as anything on the screen changes.

- **The Wi-Fi helper works right after an update.** The helper that keeps
  sound smooth on Wi-Fi could stay off until Lyte was opened a second time.
  If it ever can't do its job, the menu-bar menu says so.

- **Clearer pairing and connection errors.** When a host doesn't answer,
  Lyte says which one and what to check instead of listing packet counts.
  Point at the message to see the counts.

- **The whole PIN is visible.** The pairing sheet no longer cuts off the
  bottom of the digits.

- **Input comes back right after a network drop.** Once the network
  returned, the mouse, keyboard and clipboard could stay dead for up to
  another 2.7 seconds, waiting on a retry timer. The wait is about a
  quarter of a second.

- **Less traffic on a struggling link.** A lost input packet was sent
  again with every reply that came back, dozens of times in one round
  trip. It goes again a few times at most.

- **No blurry minutes after a Linux host starts.** While the host's clock was
  being set, Lyte mistook the correction for a congested network and cut the
  picture's bitrate, from 50 to 16 Mbps in one case.

- **A lost frame doesn't freeze the picture.** On a still, silent screen, losing
  one frame looked like a dead network: the host stopped the video, waited
  up to a second to hear from the Mac, and came back at half the bitrate. The
  host asks the Mac first, and a real freeze ends within a fraction of a
  second of the network's return.

- **Faster recovery when networks change.** The check of a new network path is
  repeated if it gets lost, and a host the Mac has already found is dialed
  at once instead of after another search.

- **No blank window when the first frame is lost.** If the network dropped
  the whole opening frame, the window stayed blank until something else
  asked the host for a fresh one. Lyte asks at once. The browser viewer
  does too.

- **The picture recovers from lost frames in one step.** Frames that
  arrived close behind a recovery keyframe were thrown away, so the frames
  after them could show damage or freeze until Lyte asked for a second
  keyframe.

- **No flash of garbage as a Linux host's freeze ends.** A frame the host was
  still encoding when the network came back could be sent without the one it
  builds on.

## 0.7.2 — 2026-12-30

- **Install and update like the author's other Mac apps.** Lyte comes as a
  disk image, `Lyte.dmg`: open it and drag Lyte to Applications. The
  one-command installer, Homebrew and in-app updates use the same file. The
  installer moved, and can now uninstall:
  `curl -fsSL https://raw.githubusercontent.com/shreeve/lyte/main/install.sh | bash`,
  ending in `| bash -s -- --uninstall` to remove Lyte.

- **A daily update check, without asking first.** If you already told Lyte
  not to check by itself, it still won't.

- **Updates in development builds.** Interactive builds from source now
  use the same Sparkle feed and public key as release builds. Diagnostic
  builds skip update checks.

- **Try the browser viewer on a trusted LAN.** The Chrome viewer shows the
  desktop, plays its audio and sends keyboard and mouse with nothing
  installed, through a WebTransport relay beside the host (Janus v1.19.0's
  `webtransport` route). Desktop traffic stays encrypted between the page
  and the host. The viewer creates a new client identity on each dial.
  See the [setup and access limitations](https://github.com/shreeve/lyte/blob/main/docs/BROWSER.md#viewer).
  Use an IPv4-only relay name on this LAN.
  `setup-host.sh` now flags hosts that also advertise IPv6.

- **The Linux host runs root-owned code.** `install-host.sh` and
  `deploy-host.sh` now put the service's binary under
  `/usr/local/lib/lyte` and its knobs in `/etc/lyte/host.conf`, both
  root-owned, so code running as the seat user can no longer plant a
  binary or environment that runs with `CAP_SYS_ADMIN`. Reinstall once
  (`Host/Scripts/install-host.sh`): it copies an existing
  `~/.config/lyte/host.conf` and leaves it in place. Edit knobs with
  `sudoedit /etc/lyte/host.conf`.

- **Audio starts clean.** Audio that arrives before the Mac's audio
  engine is running no longer overfills the buffer and re-centers every
  100 ms; playout starts at its target depth on the first pull.
- **A still screen costs almost nothing upstream.** The Mac sent a
  feedback report 25 times a second whether or not anything arrived
  (about 25 kbps). Against a host that agrees (capability key 17), it now
  reports when something arrives (repeated twice within 200 ms, in case
  one is lost), plus a heartbeat every 2 s; the host no longer expects feedback when it has sent nothing. Needs both a
  new client and a new host; either one alone behaves as before.

## 0.7.1 — 2026-09-26

- **Type a host address.** The connection window takes a host name or
  IPv4 address, with an optional port (41151 by default), for a host on a
  routed or mDNS-less network. A paired host connects at once; an address
  no pin knows asks which paired host lives there, or pairs a new one with
  its key and PIN as an unadvertised host does. Connecting to a restarting
  host retries on the reconnect schedule within the same 45 s, and
  Disconnect works while connecting.
- **The pointer lands on the pixel under it.** Absolute moves landed one
  pixel up and left of the cursor on nearly every pixel of the host
  screen; clicks and hovers now hit the exact pixel.
- **Rate recovery on a quiet screen.** After a Wi-Fi collapse, a still
  desktop returns to its pre-collapse video rate within seconds once the
  air clears, instead of starting the next motion under a low cap for
  minutes; fresh loss or queueing takes the restored rate back at once.
- **Audio from a slow host clock.** A host whose audio clock runs slower
  than the Mac's no longer degrades into concealment after a minute or
  two: a packet that arrives just after its slot was concealed now plays.
- **Waking from quiet.** The sound that ends an announced audio quiet
  plays from its first packet, also when those packets arrive out of
  order, and the host's shorter wake burst (100 ms) no longer makes the
  Mac discard its head. Announced quiet no longer counts as underrun in
  the stats.

## 0.7.0 — 2026-09-26

- **⌘ shortcuts reach Linux as Ctrl (breaking).** In a stream, ⌘ plus a
  letter is sent as Ctrl plus that letter: ⌘S saves, ⌘Z undoes, ⌘⇧Z is
  Ctrl+Shift+Z. The chord follows the letter your layout types (Dvorak or
  AZERTY ⌘S is Ctrl+S; a layout that types no a–z letter sends Super).
  Enabled app shortcuts stay on the Mac: ⌘R Reconnect, ⌘D Disconnect, ⌘N,
  ⌘W, ⌘Q, ⌘H, ⌘M, ⇧⌘M, ⇧⌘H, ⌥⌘I and ⌥⌘C; for Ctrl+R, Ctrl+D or Ctrl+N
  use the physical Ctrl key. Typing on after a ⌘ chord sends no stray
  Ctrl.
- **Terminals (breaking).** ⌘C in a Linux terminal is Ctrl+C, which
  interrupts. Copy and paste there with ⌘⇧C and ⌘⇧V (Ctrl+Shift+C and
  Ctrl+Shift+V); Share Clipboard moved from ⌘⇧C to ⌥⌘C to free them.
- **Secure Keyboard Entry** (Actions menu, off by default) keeps other
  apps from reading your keystrokes while a stream window is key. It also
  blocks password-manager autotype and text expanders while on.
- **Paired hosts off the local network.** A paired host that discovery
  does not see is listed as "last seen at address:port" and dials its
  pinned address.
- **Client fixes.** The host cursor keeps its scale after a window
  resize. Builds signed with the self-signed Lyte Dev identity launch
  again. Development builds report the latest release's version. The
  embedded Sparkle is arm64 only. Audio after an announced quiet no longer
  loses the start of the next sound. Video recovers faster when playback
  flushes: the keyframe that tripped the flush is kept, not dropped and
  asked for again. A frame the Mac cannot decode no longer freezes the
  picture: the client flushes and asks for a fresh keyframe. Pairing
  ends with a goodbye, so a `--pair` host exits at once.
- **Wi-Fi rate recovery.** A brief Wi-Fi delay spike
  whose queue is already draining no longer drops the stream to a few
  Mbps; after a real dip the rate climbs back to where it was within a
  few seconds instead of half a minute; a fall from the ceiling no longer
  holds the climb for 10 s; and a restart after a blackout begins at half
  the proven rate, not at the ceiling.
- **Why a keyframe was asked for.** Each keyframe the Mac asks for now
  names its cause in the stats overlay's "idr" row, in `lyte-cli
  wire-view`, and in the app's log ("lyte video: IDR requested after
  frame N — cause").
- **Host.** Input carrying a key or button code the host never declared
  is refused. Dropped file names can no longer become hidden dotfiles, and
  a transfer that fails its final rename leaves no staging file behind.
  The capture card is found automatically (`--drm-device` overrides it).
  Handshake flood protection and retry-cookie state now last for the
  whole host process instead of resetting with each session, and the
  flood statistics are cumulative. `--audio-bitrate-kbps` accepts 1–512.
  Every `host.log` line now starts with its UTC time (ISO 8601,
  milliseconds).
- **Browser.** The proof page no longer forwards volume keys, matching the
  Mac client.
- **One-command install.** `curl -fsSL https://raw.githubusercontent.com/shreeve/lyte/main/Scripts/install.sh | bash`
  installs the latest release, and only a notarized one signed with
  Lyte's Developer ID.

### Migration

- Removed (breaking): `lyte-host --wire-out`, `--no-vbv-reconfigure` and
  `lyte-host advertise`; the `lyte-eye` probe; the host's handshake
  witness (`LYTE_HANDSHAKE_WITNESS_JSONL` on the host); `lyte-cli`
  `wire-discover`, `wire-unpair`, `decode-probe`, `corpus-gen`,
  `corpus-gate`, and `wire-view --input-script` and `--audio-prime`.
- `lyte-host` refuses a session flag given without `--wire-listen`
  (breaking for scripts that passed them in file mode).
- `lyte-cli wire-view` prints its stats as `name=value` fields.

## 0.6.0 — 2026-09-24

The first release installed with Homebrew and updated in place.

- **Install and updates.** `brew install --cask shreeve/tap/lyte`; the app
  then updates itself (Lyte → Check for Updates…). Releases are signed with
  a Developer ID and notarized, so the app's identity, and with it the
  Local Network permission and the helper's approval, carries across
  updates.
- **A new icon** in the Dock and Finder, and a matching menu-bar glyph.
- **Security.** A malformed pointer or scroll event could crash the host,
  and a hostile host could crash the Mac client; both now refuse bad
  values. The root helper is registered only after its signature checks
  out. Copies a password manager marks as concealed stay on the Mac.
  File-drop names can no longer reach a subdirectory. The host's
  handshake throttle now challenges a flood instead of starving real
  clients.
- **Roaming.** The Mac answers the host's path challenge, so moving between
  networks keeps the session instead of redialling, and roaming keeps
  searching for a host that moved.
- **Input.** Caps Lock and the ISO, JIS and context-menu keys reach the
  host. Held keys survive a short network hitch; a key the host would
  repeat is released after two seconds of silence, and modifiers and mouse
  buttons when the session ends.
- **Lower latency.** The host numbers and seals video as the pacer releases
  it, so a frame's first packet leaves in about 10 µs instead of after the
  whole frame is sealed, and stale repairs and phantom loss are gone.
- **Quitting** sends the host a goodbye; a dial in progress is cancelled on
  Disconnect or Quit.

### Migration

- Host flags removed: `--backend`, `--encoder`, `--ratchet` and
  `--require-cookie` (the retry cookie is always armed). New:
  `--drm-device`.
- Host paths follow XDG: `~/.config/lyte/` (identity and `host.conf`),
  versioned binaries behind `~/.local/bin/lyte-host`
  (`Host/Scripts/deploy-host.sh`), the log in `~/.local/state/lyte/`.
  Existing identity files were copied and verified; the old ones are left
  in place.
- A fresh install's `host.conf` no longer turns on clipboard sync.
- A second listener on a port another socket holds now refuses to start.
- `lyte-cli`: `wire-listen`, `--arq-ping` and `--register-helper` are gone.
- Signed builds use the hardened runtime, so a debugger cannot attach to
  them; debug an unsigned build.
- The app honours the benchmark and diagnostic environment only in a bundle
  built with `Scripts/make-app.sh --diagnostics`.
