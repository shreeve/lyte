# The five-minute hiccup — pup's location service scans Wi-Fi

> **Status:** Historical — current truth: [OPERATIONS.md](../OPERATIONS.md#a-stream-that-hiccups-on-a-rhythm).

**Date:** 2026-12-30 · **Machines:** the Mac (client) and pup (host, Wi-Fi
only, 5 GHz channel 157, −60 dBm, power save off)

## Verdict

**Every 306 seconds GNOME's location service (`geoclue`) has pup's Wi-Fi radio
leave its channel for 5 to 6 seconds to list nearby networks.** Packets wait
100 ms and more while it is away. The rate estimator reads that as a queue and
cuts the bitrate. Lyte is not at fault, and neither is the Mac's Wi-Fi.

## Evidence

1. **The rhythm, from the host log.** 580 bitrate falls for "queuing-delay
   overuse" since October form 388 separate episodes. Of the 380 gaps under an
   hour, 300 are within 8 s of a multiple of 306 s. Chance would give 20.
2. **The side, from pings.** Both machines pinged the router ten times a
   second for 21 minutes, with no stream running:

   | Pings over 40 ms | pup | Mac |
   |---|---|---|
   | during pup's four full scans | 67 of 232 | 0 of 225 |
   | the rest of the time | 18 of 12,186 | 25 of 11,827 |

   pup's median went from 1.9 to 12.7 ms during a scan, and its worst was
   137 ms.
3. **The scans, from the kernel.** `iw event` on pup recorded them at 23:31:30,
   23:36:37, 23:41:43 and 23:50:46, each 5.0 to 6.3 s long. The longer last
   gap follows a reassociation, which restarted the timer.
4. **The requester, from D-Bus.** `busctl monitor fi.w1.wpa_supplicant1` caught
   `geoclue` calling `Scan` 3 ms before the 23:55:51 scan began.

Location Services and automatic time zone were on. Night Light and automatic
weather location, the usual other customers, were off, so automatic time zone
is the likely one. That was not traced.

## Not the August stall

The [August study](20260801-075746-lyte-pup-scan-stall-study.md) found stalls
every 10 seconds and first blamed scanning by pup. Its first addendum
overturned that: the router's 6 GHz radio was going silent. NetworkManager's
own scans are ruled out here too, because pup's profile is pinned to one access
point and the only `Scan` call came from `geoclue`.

## Two other causes in the same log

- **Bitrate cuts just after the host boots.** Time sync steered the clock Lyte
  stamped packets with, which looked like a growing queue. Lyte reads the raw
  hardware clock instead.
- **A 4.2-second freeze** at 22:27:50 was a package upgrade restarting pup's
  NetworkManager.
