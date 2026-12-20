# Lyte handoff

Reference snapshot, 2026-12-19. Start on `main`. Read [AGENTS.md](AGENTS.md),
check `git status -sb`, then use the [catalog](docs/README.md) for the
current contract. [Testing](docs/TESTING.md) lists prerequisites and gates.

## Release and checks

- Latest published Mac app is **0.7.1**. [0.7.2](CHANGELOG.md) is
  unreleased. Preview with `Scripts/release.sh 0.7.2 --notes`.
  The owner handles dating and publishing it. Verify the public signed
  feed before requiring signatures in 0.7.3 ([release guide](docs/RELEASING.md)).
- Interactive development builds now start Sparkle. Diagnostics omit both
  updater keys. Local builds use `.build/Lyte.app`. On pop, Homebrew's
  0.7.1 is in `/Applications/Lyte.app`. Quit it before launching a local build.
- Run `Scripts/CI/test-all-macos.sh` and `Scripts/CI/test-all-pup.sh` before
  landing. The separate [Chrome smoke](docs/TESTING.md#browser-smoke--browserscriptssmoke-chromesh)
  uses OpenSSL 3. Live runs require approval under [safety](AGENTS.md#safety).

## Reference setup

- `ssh pup` reaches the Wi-Fi host at `10.0.0.249`. Avahi uses IPv4.
  `lyte-host.service` listens on UDP 41151. The installed link points to
  `/usr/local/lib/lyte/versions/578219f1366f/lyte-host`. Keep the service,
  `/etc/lyte/host.conf` and identity untouched. See [operations](docs/OPERATIONS.md).
- Janus 1.19.0 runs as user service `janus.service`. The site in
  `~/.config/janus/sites/lyte.caddy` serves `~/lyte-www` at `https://lyte.local/`
  and relays `/lyte` to UDP 127.0.0.1:41151. Staging is manual.
- Trusted LAN only. The default host admits unpaired clients. The viewer
  generates a fresh identity per dial. One desktop session at a time.

## Next work

1. [Browser](TODO.md#browser). Start with an isolated reconnect test for
   the viewer. Cover fresh identity and paired-only admission before
   changing storage. See [viewer](docs/BROWSER.md#viewer) and [host pairing](TODO.md#security-and-pairing).
2. Owner decisions include mandatory pairing before 1.0, sudo on pup,
   its seconds clock and single-shard parity ([TODO](TODO.md#product)).
3. [Remote access](docs/REMOTE-ACCESS.md) is a proposal awaiting review.
   There is no managed service or dynamic Janus route API today.
