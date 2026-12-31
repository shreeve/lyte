# Lyte handoff

Reference snapshot, 2026-12-31. Start on `main`. Read [AGENTS.md](AGENTS.md),
then the [catalog](docs/README.md). [Testing](docs/TESTING.md) lists the gates.

## Release and checks

- Latest published Mac app is **0.7.2** ([changes](CHANGELOG.md)). The owner
  publishes releases with the script Lyte shares with the owner's other Mac
  apps ([release guide](docs/RELEASING.md)). A push to `main` that changes
  `website/dist` deploys the [website](website/README.md).
- Local builds use `.build/Lyte.app` and start Sparkle; diagnostic builds
  skip it. Quit any installed copy before launching one.
- Run `Scripts/CI/test-all-macos.sh` and `Scripts/CI/test-all-pup.sh` before
  landing. The separate [Chrome smoke](docs/TESTING.md#browser-smoke--browserscriptssmoke-chromesh)
  uses OpenSSL 3. Live runs require approval under [safety](AGENTS.md#safety).

## Reference setup

- `ssh pup` reaches the Wi-Fi host at `10.0.0.249`. Avahi uses IPv4.
  `lyte-host.service` listens on UDP 41151. The installed link points to
  `/usr/local/lib/lyte/versions/5deb1645ba39/lyte-host` (`4a3ca5e7`); the
  previous version is `578219f1366f`. Keep the service,
  `/etc/lyte/host.conf` and identity untouched. See [operations](docs/OPERATIONS.md).
- Janus 1.19.0 runs as user service `janus.service`. The site in
  `~/.config/janus/sites/lyte.caddy` serves `~/lyte-www` at `https://lyte.local/`
  and relays `/lyte` to UDP 127.0.0.1:41151. Staging is manual.
- Trusted LAN only. The default host admits unpaired clients. The viewer
  generates a fresh identity per dial. One desktop session at a time.

## Next work

1. Watch the first live sessions on #263–#271 for freezes, then move pup to
   Ethernet once it is plugged in. The matching Mac build is `.build/Lyte.app`. Keep [pup's location service off](docs/OPERATIONS.md#pups-location-service-stays-off).
2. [Browser](TODO.md#browser). Start with an isolated reconnect test for
   the viewer. Cover fresh identity and paired-only admission before
   changing storage. See [viewer](docs/BROWSER.md#viewer) and [host pairing](TODO.md#security-and-pairing).
3. Owner decisions include mandatory pairing before 1.0, sudo on pup,
   its seconds clock and single-shard parity ([TODO](TODO.md#product)).
4. [Remote access](docs/REMOTE-ACCESS.md) is a proposal awaiting review.
   There is no managed service or dynamic Janus route API today.
