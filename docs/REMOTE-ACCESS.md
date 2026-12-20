# Remote access and device management

**Proposal for owner review.** Lyte has no Director, managed relay or
automatic Internet traversal today. This document changes no wire contract,
package boundary, deployment or release plan. The current paths are in
[Architecture](ARCHITECTURE.md#data-flow) and [Browser](BROWSER.md#viewer).

## Experience

A user enrolls a computer once, sees it alongside local computers, and
chooses **Connect**. The host reports whether its single seat is available,
in use or offline. The native app and browser should show the same inventory
and explain an access denial. Keep route details in session diagnostics.

[UniFi Remote](COMPARISON.md#unifi-remote) illustrates the enrollment
workflow. Start with one owner and their computers. Shared access, support
invitations and team administration can follow separately. Hardware KVM
is outside this proposal.

## Responsibilities

| Component | Proposed responsibility |
|---|---|
| Janus | Serve the dashboard and viewer, terminate TLS and WebTransport, and notify clients of inventory changes over Hub. Keep control endpoints private. |
| Director | Authenticate users and enrolled devices, enforce grants, coordinate connection attempts and allocate relay sessions. |
| Relay | Associate two authorized endpoints for a bounded session and forward opaque Lyte datagrams. |
| Host | Make the final access and seat decision, enforce pairing, and end revoked sessions. |
| Clients | Verify host identity, select a route and run the existing Lyte session. |

Start with a self-hosted deployment. The Director and Relay could share
one process while keeping their responsibilities separate. Store owners,
device records, grants, revocations and minimal history in SQLite. Treat
presence, candidates and allocations as expiring state. Rebuild presence
after a restart. Existing paired LAN access must work without an account
or a running Director. Define the lifetime of managed access during an
outage before offering it.

## Enrollment and connection

1. The owner issues an expiring, single-use installation invitation.
   The device creates credentials locally. Confirm the device identity
   with the owner before granting access. Keep the Noise private key on
   the device and use separate management credentials.
2. Match the existing pinned host public key hash (`pkh`) across Bonjour,
   saved pairings and the directory. Names and addresses are hints. A
   changed key requires explicit review. Enrollment alone confers no
   desktop access.
3. The host maintains an outbound control connection. On a Hub notification
   fetch a freshly authorized inventory from the Director. Hub membership
   and channel names do not enforce device permissions.
4. On **Connect**, check grants and host availability. For native clients
   prefer LAN UDP, then direct Internet UDP established through
   [ICE](https://www.rfc-editor.org/rfc/rfc8445.html) connectivity checks
   with [STUN](https://www.rfc-editor.org/rfc/rfc8489.html). Prepare a
   relay fallback while checking direct reachability. Select one path
   before starting the Noise session. Keep desktop traffic off the Director.
5. A browser uses a reachable Janus site. Retain the existing short path
   on a trusted LAN. For Internet access, investigate one fixed Janus
   route to a local relay process. The remote host establishes its own
   outbound path to that relay. A browser must never select an arbitrary
   UDP destination.

```text
Today    browser ──WebTransport── Janus ──UDP── lyte-host
Proposed browser ──WebTransport── Janus ──UDP── Relay ◄── outbound host path
Proposed native  ───────────── direct Lyte-UDP ────────────── host
Fallback native  ───────────────► Relay ◄──────────────────── host
```

## Boundaries and acceptance

- Janus's [existing route](BROWSER.md#live-setup-janus-relay) is fixed
  in configuration. Its optional ticket admits a connection to that
  route. The Director must authorize each participant for one allocation
  and the host must separately verify the client. Test denial, expiry,
  replay, revocation during a session and simultaneous seat requests.
- Preserve one datagram per hop and the [1,152-byte budget](PROTOCOL.md#datagram-budget).
  Measure loss, queue age, latency and throughput. A native relay listener
  needs a separate address or port where Janus already owns UDP 443.
  Assess networks that block UDP separately.
- A compromised origin can replace browser code and configuration.
  Define trusted delivery and browser key persistence before relying on
  the viewer for remote access. Never distribute a pairing PIN with the page.
- Keep the current [Janus decision](decisions/20260929-080000-browser-relay-janus.md)
  in force. A managed path requires a new decision. Do not assume existing
  path migration handles a carrier switch.

## Open decisions

1. How should a browser retain, recover and revoke identity? Which local
   pairings remain independent of managed access during a service outage?
2. Should the first deployment use Janus authentication or a separate
   account provider? How quickly must revocation reach a disconnected host?
3. Can [TURN](https://www.rfc-editor.org/rfc/rfc8656.html) meet the native
   and browser requirements? Compare it with a dedicated relay before
   designing a new carrier. Decide whether TCP fallback is warranted.
4. Does this work take priority over the [browser backlog](../TODO.md#browser)
   and additional native hosts?

If approved, first prove mandatory pairing and reconnects with isolated
test peers. Then exercise a single-owner directory, a relayed browser
session across two networks, a relayed native session and finally direct
traversal. Require a test host with no inbound forwarding. Verify a local
session survives a directory outage and that revocation meets the agreed
deadline. Live reference-rig work remains subject to [safety rules](../AGENTS.md#safety).
