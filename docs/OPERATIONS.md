# Operations

The reference rig, the host's installed layout, deploy and rollback,
pairing, uninstall, and the safety runbook. Everything after the rig
section applies to any installed host. Fresh-machine installation is in
[`Host/INSTALL.md`](../Host/INSTALL.md); facts that change from day to day
(the interface in use, the deployed version) are in
[`HANDOFF.md`](../HANDOFF.md).

## The rig

| Machine | Role | Facts |
|---|---|---|
| `pup` | Linux reference host | Ubuntu 26.04; Intel Meteor Lake GPU drives the panel (Direct Eye and VAAPI run there); RTX 4050 with no attached connectors. Wi-Fi only: `10.0.0.249` on `wlp0s20f3`, where the service advertises (the wired leg, `10.0.0.232` on `enxf8e43b7ede7c`, is absent). avahi advertises IPv4 only ([name resolution](#name-resolution-ipv4-only)). Swift 6.1.2 at `/usr/local/bin/swift`. `ssh pup`. |
| the Mac | client and development machine | Homebrew installs `/Applications/Lyte.app`. Local builds use `.build/Lyte.app`. Both share a bundle identifier. See [HANDOFF.md](../HANDOFF.md) for the current installation. |

The standing host is `lyte-host.service` on UDP **41151**, advertised over
mDNS on the interface named by `--advertise-interface` in its `host.conf`.
When that interface is down, discovery finds nothing: `Lyte.app` still
lists a paired host as "last seen at address:port" and dials that pinned
address. For a new address, type a hostname or IPv4 address and optional
`:port` in the connection window. Choose an existing pairing or **Pair a
New Host…**. The CLI also supports direct connections.
Point `--advertise-interface` at a live interface and restart the
service:

```sh
ssh pup "sudo sed -i 's/--advertise-interface [^ ]*/--advertise-interface <iface>/' /etc/lyte/host.conf && sudo systemctl restart lyte-host"
```

On pup the operator retained the old unit in
`~/lyte-root-migration-20260928T191035Z` and the earlier user-local
versions. Preserve these recovery files. Use the normal
[version rollback](#deploy-and-roll-back) for current deployments.

`lyte-cli wire-view 0 --host <address> --host-port 41151 --host-key <key>`
dials an address directly without discovery (`0` binds a free local port).
The key is the 64-hex-digit line `noise: host static public key …` that
`lyte-host` logs at start; once paired, `--host-key` can be omitted.

### Name resolution: IPv4 only

pup's avahi advertises `pup.local` with its IPv4 address only. Otherwise it
also publishes pup's global IPv6 addresses, and a browser dials those
first: the page still loads (TCP falls back to IPv4), but WebTransport's
QUIC dial to the relay is refused on IPv6 and never falls back, so the
browser viewer cannot connect. Janus's `lan` mode, like `lyte-host` and
the native client, is IPv4-only by design; the global addresses are
routable from outside, so nothing should listen on them. pup keeps IPv6
for everything else.

`/etc/avahi/avahi-daemon.conf` (the original is `avahi-daemon.conf.pre-ipv4only`):

```ini
use-ipv6=no
publish-aaaa-on-ipv4=no
```

Applied with `sudo systemctl restart avahi-daemon`; `lyte-host` files its
`_lyte._udp` record again by itself within a second (`discovery: record
withdrawn (avahi-daemon went away) — filing it again`). Check from the Mac
that only the IPv4 address comes back, and undo by restoring the original:

```sh
dns-sd -G v4v6 pup.local     # Add … pup.local. 10.0.0.249, and no IPv6 line; Ctrl-C to stop
ssh pup 'sudo cp -p /etc/avahi/avahi-daemon.conf.pre-ipv4only /etc/avahi/avahi-daemon.conf && sudo systemctl restart avahi-daemon'
```

`Host/Scripts/setup-host.sh` flags a host whose avahi still advertises IPv6.

### A stream that hiccups on a rhythm

Suspect the host's Wi-Fi before Lyte. This has cost two long
investigations, and one command shows whether it is at fault. It runs for 11 minutes, with no
stream needed, and lists the radio's scans and every ping to the router over
40 ms in order of time:

```sh
ssh pup 'gw=$(ip route | awk "/^default/ { print \$3; exit }")
  { sudo -n timeout 660 iw event -t -f | grep scan | cut -c1-60 &
    ping -D -i 0.1 -w 660 "$gw" | tr -d "[]" | awk -F"time=" "\$2 + 0 > 40"
    wait; } | sort -n'
```

| What it shows | Cause | Fix |
|---|---|---|
| Bursts of slow pings between `scan started` and `scan finished`, about 306 s apart | The host is scanning. GNOME's location service does it, most likely for the automatic time zone ([study](history/20261230-235900-pup-location-scan-stalls.md)) | Ethernet, or [turn the location service off](#pups-location-service-stays-off) |
| Bursts about 10 s apart and no scans | The access point's radio is going silent ([study](history/20260801-075746-lyte-pup-scan-stall-study.md), first addendum) | Ethernet, or another band |
| Pairs of scans under 0.1 s, with a slow ping at most | Untraced and minor | |
| Few slow pings | Not the host's Wi-Fi: ping the router from the Mac the same way | |

A clean result does not clear Lyte: a stream can hiccup for more than one
reason. Ethernet removes the host's radio from the path and avoids both. In the host log
the same fault reads `rate: ↓ … (queuing-delay overuse)` at a steady spacing.
To name the program behind a scan, watch who calls `Scan` until one happens:

```sh
ssh pup 'sudo busctl monitor fi.w1.wpa_supplicant1 | grep -m1 "Member=Scan *$"'   # Sender=:1.62
ssh pup 'busctl status :1.62 | grep Comm='                                   # Comm=geoclue
```

### pup's location service stays off

Off since 2026-12-31, because its scans stall the stream. The setting stops
the desktop asking for a location, and the mask keeps anything else from
starting the service, across restarts and upgrades. pup's time zone does not
follow its location.

```sh
gsettings set org.gnome.system.location enabled false   # in pup's desktop session
sudo systemctl mask --now geoclue.service
systemctl is-enabled geoclue.service                    # masked
```

To undo, set it to `true` and run `sudo systemctl unmask geoclue.service`.

**Agents on the Mac.** Verify `ssh pup` from the shell running the gate.
If it reports `No route to host`, check the network, SSH alias and macOS
Local Network permission for that shell. Use an authorized environment
that can reach the reference host.

## Build on pup

pup is shared. Every build, suite and gate there runs through its CPU pool,
`ripsaw run -j PROJECT:JOB -t LIMIT -- COMMAND`, never as a plain process over
ssh. The pup gate does this itself.

The Host manifest references `../Wire` and `../Common`, so the three
packages are synced as siblings:

```sh
rsync -a --delete --exclude .build Wire/   pup:src/Wire/
rsync -a --delete --exclude .build Common/ pup:src/Common/
rsync -a --delete --exclude .build Host/   pup:src/lyte-host/
ssh pup 'cd ~/src/lyte-host && \
  LD_LIBRARY_PATH=$HOME/.local/lib/swift-compat ripsaw run -j lyte:build -t 30m -- \
  swift build -c release -Xswiftc -warnings-as-errors'
```

The `LD_LIBRARY_PATH` shim exists only for Swift 6.1.2's build tools, which
want `libxml2.so.2` where Ubuntu 26.04 ships `.so.16`:

```sh
mkdir -p ~/.local/lib/swift-compat
ln -sf /usr/lib/x86_64-linux-gnu/libxml2.so.16 ~/.local/lib/swift-compat/libxml2.so.2
```

It is not a product dependency. No media-library environment exists: Opus
is built from Common's pinned source, and the pup gate fails if `lyte-host`
links libav. The standing service always runs a release build.

## Installed layout

The service runs as the seat user, but what it executes and reads its
arguments from is root's: code running as the seat user cannot plant a
binary, `LD_PRELOAD` or other environment that then runs with
`CAP_SYS_ADMIN`. Its identity and log stay in the seat user's XDG
directories (`XDG_CONFIG_HOME` and `XDG_STATE_HOME` move them when set to
absolute paths; the installer writes the resolved paths into the unit).

| What | Path |
|---|---|
| Knobs (`LYTE_HOST_ARGS` only) | `/etc/lyte/host.conf` (root, 0644; edit with `sudoedit`) |
| Identity | `~/.config/lyte/noise_static.key`, `~/.config/lyte/paired_clients` (0600, directory 0700) |
| Executable the unit runs | `/usr/local/lib/lyte/lyte-host` → `versions/<sha256-12>/lyte-host` (root) |
| The `lyte-host` command | `/usr/local/bin/lyte-host` → the executable above |
| Pairing control socket | `/run/user/<uid>/lyte/control.sock` (0600, directory 0700), while the service runs |
| Deploy bookkeeping | `/usr/local/lib/lyte/previous` |
| Legal payload | `/usr/local/share/doc/lyte/` |
| Audio crash ledger | `~/.local/state/lyte/audio_default_sink.prev` |
| Log | `~/.local/state/lyte/host.log` (0600); over 64 MiB it moves to `host.log.1` at the next start, and the running host moves its own output the same way at every session boundary and once a minute |
| Unit | `/etc/systemd/system/lyte-host.service` (system unit with `User=`, ambient `CAP_SYS_ADMIN`, `Restart=always`) |

The host mints its identity on first run; it survives deploys, reinstalls
and uninstalls. The service serves sessions in turn in one process
([service loop](ARCHITECTURE.md#host-linux)).

## Deploy and roll back

Run as the seat user in the Host package (`Host/` in a checkout,
`~/src/lyte-host` on pup), after a release build:

```sh
cd ~/src/lyte-host                          # or Host/ in a checkout
./Scripts/deploy-host.sh --restart            # copy to versions/<id>, flip the link, restart
./Scripts/deploy-host.sh --status             # active and previous version, sha256 check
./Scripts/deploy-host.sh --rollback --restart # flip back (a second rollback undoes the first)
```

A deploy copies `.build/release/lyte-host` (and `lyte-audio-check` when
built) into the root-owned `/usr/local/lib/lyte/versions/<first 12 hex of
its sha256>/` and swaps `/usr/local/lib/lyte/lyte-host` in one rename;
every write goes through `sudo`. It never rewrites a version in place, and
redeploying the active binary is a no-op. The newest five versions
(`--keep N`) plus the active and previous ones are kept. `--restart` runs
`sudo systemctl restart lyte-host`; without it the running process keeps
its open executable until the next restart. It also links
`/usr/local/bin/lyte-host` to the active binary, unless something else has
that name. If the seat user has their own `~/.local/bin/lyte-host`, which a
shell may find first, the deploy says so and prints the command that removes
it. It never removes it.

Verify a restart:

```sh
systemctl is-active lyte-host
pid=$(systemctl show lyte-host -p MainPID --value)
sudo readlink /proc/$pid/exe            # …/versions/<id>/lyte-host
sudo grep CapAmb /proc/$pid/status      # 0000000000200000 (CAP_SYS_ADMIN)
tail -40 ~/.local/state/lyte/host.log   # "noise: awaiting client handshake on port 41151"
```

To change flags, `sudoedit /etc/lyte/host.conf` and restart. Unit
lifecycle lines are in `sudo journalctl -u lyte-host`.

## Pairing a client

On the host, in any terminal (SSH included), as the user the service runs
as:

```sh
lyte-host pair
```

It shows a QR code, a link, and a six-digit PIN, and counts down. On the
other computer, open the link, or paste it into Lyte's connection window,
and choose **Pair**. Or hand it to the signed CLI
(`Scripts/build-cli.sh`), which uses the app's pinned hosts and Keychain
identity:

```sh
lyte-cli wire-pair 'lyte://pair?…'     # or: lyte-cli wire-pair -   and paste the link
```

- The service keeps running: nothing is stopped or restarted, and no
  second host runs.
- The link and the PIN work once, for five minutes, for three tries in
  all. Ctrl-C, a closed terminal, or a dropped SSH session ends them at
  once. Keep them private: until it is used, whoever has the link can pair.
- The command says which key paired, by its fingerprint. Lyte shows the
  same fingerprint.
- A computer that is already streaming is never interrupted. The command
  says so, and the new one can connect when that session ends.
- The link holds this computer's IPv4 address: the advertised interface's,
  else a wired one before Wi-Fi before the rest. `--address 10.0.0.5` names
  another.
- Without a UTF-8 terminal 45 columns wide, the link and PIN appear
  without the QR code.

Installed Lyte opens `lyte://` links. A development build does not claim
them, because it shares the installed app's identity and a click could
start the wrong copy; paste the link there instead.

**How the command reaches the service.** The host listens on
`$XDG_RUNTIME_DIR/lyte/control.sock` (`/run/user/<uid>/lyte/`; socket 0600,
directory 0700) and answers only its own user. The login makes that
runtime directory, so on a host where nobody is logged in the socket
appears at the next login; `loginctl enable-linger USER` keeps it. The
service runs the same with or without the socket, and `host.log` says
which (`pairing: lyte-host pair can reach this host`). The link and the PIN
are never logged.

**Require pairing.** Pairing records keys. The default service still admits
unpaired clients that know the host public key. To restrict it, add
`--require-paired` to `LYTE_HOST_ARGS` in `/etc/lyte/host.conf` and restart
the service, before or after the first pairing. An unpaired client is then
ignored, except while `lyte-host pair` waits: it may connect for up to 20
seconds to pair, and gets no screen, sound, input, clipboard, or files
until it has. Verify that a paired client reconnects before relying on
remote access. A fresh browser dial lacks a persistent pairing
([viewer limits](BROWSER.md#viewer)). The reference setup currently relies
on a trusted LAN. See [deferred work](../TODO.md#security-and-pairing).

Pairing changes trust: agents follow
[the standing rig rules](../AGENTS.md#safety) on pup.

## Safety

The rules are repository law ([AGENTS.md](../AGENTS.md#safety)); this is
why they hold and how the tools enforce them.

- **Identity.** Losing `~/.config/lyte/noise_static.key` unpairs every
  client, with no undo. The pup gate and the benchmark's handshake leg
  fingerprint the identity, both `host.conf` locations,
  `/etc/lyte/lyte-host.conf`, the pre-XDG copies, the unit and the deployed
  links before and after
  (`Scripts/lib/pup-side.sh`) and fail on any change or unreadable file;
  a handshake leg that dies after its restart re-checks on the way out.
- **The standing port.** A listener on a port another socket holds
  refuses to start, so a stray host on 41151 fails rather than sharing the
  service's traffic.
- **One Direct Eye.** A second eye on the DRM seat (a hand-run
  `lyte-host`) blacks the interactive screen. `lyte-control-peer` has no
  eye and is safe beside the service.
- **Hand-run binaries.** `/tmp` is mounted `nosuid`, which strips file
  capabilities, so a hand-run host lives under the home build tree.
- **`lyte-uinput-check` reaches the desktop.** Its virtual devices join
  seat0, so on a host with a live session it types `a`, clicks and moves
  the pointer there. For the run, keep them off the seat with a udev rule
  (`ACTION=="add", SUBSYSTEM=="input", ATTRS{name}=="Lyte Virtual *",
  ENV{ID_SEAT}="seat-lytecheck"` in `/etc/udev/rules.d/`, then
  `udevadm control --reload`), and remove it afterwards: the service's own
  devices use the same names.
- **Ambient `CAP_SYS_ADMIN`.** The unit runs a root-owned binary with
  arguments from the root-owned `/etc/lyte/host.conf`, through a fixed
  `sh -c` that runs as the seat user with `set -f`, so the seat user cannot
  choose the code or environment that holds the capability. On pup the seat
  user also has password-free sudo, which makes the account
  root-equivalent regardless ([TODO.md](../TODO.md)).
- **netem.** `Scripts/netem/port-netem.sh` shapes one `(source port,
  destination /32)` flow and removes only the qdisc it installed.
  `Scripts/benchmark-netem.sh` arms cleanup before the apply, refuses to
  run if its qdisc is already present, and refuses a port that
  `lyte-host.service` does not own; 41151 additionally needs
  `LYTE_BENCHMARK_ALLOW_STANDING_PORT=1`.
- **Benchmarks.** `Scripts/benchmark-app.sh` publishes its diagnostic
  build to `.build/Lyte.app` under the installed app's bundle identity,
  refuses to start while any Lyte process runs, and restores the plain
  app when it exits ([TESTING.md](TESTING.md#live-benchmarks-pup)). Its
  `handshake-only` leg restarts the standing service.
- **The pup gate** builds in `~/src/lyte-gates/deterministic/` and never
  deploys or restarts the service.

## Pre-XDG leftovers

Hosts installed before the XDG layout may still hold these. `lyte-host`
never writes them, and an identity file missing from `~/.config/lyte/` is
copied from `~/.config/lyte-host/` once (0600, verified byte-for-byte).

| Path | What it was | Removal |
|---|---|---|
| `~/.config/lyte-host/{noise_static.key,paired_clients}` | pre-XDG identity, kept as a read-only backup | owner's decision; the pup gate verifies it unchanged while present and tolerates its absence |
| `/etc/lyte/lyte-host.conf` | pre-XDG knob file | owner may remove this legacy file only. Keep the current `/etc/lyte/host.conf` and its directory. |
| `/usr/local/bin/lyte-host`, a file and not a link | pre-XDG installed binary; it hides the `lyte-host` command | `sudo rm /usr/local/bin/lyte-host` |
| `/tmp/lyte-host-session.log` | pre-XDG log (world-readable) | `rm -f /tmp/lyte-host-session.log` |
| `~/.config/lyte-host/portal_token` | portal-era state, unused since the portal was removed | owner's decision |

Agents never delete these; the owner removes them by hand.
`Host/Scripts/setup-host.sh` lists the ones it finds with the exact command.

## Uninstall

```sh
Host/Scripts/uninstall-host.sh          # unit, link, versions, legal payload; keeps host.conf
Host/Scripts/uninstall-host.sh --purge  # also host.conf and the logs
```

Neither touches identity at either location; remove it by hand only to
unpair every client (there is no undo).
