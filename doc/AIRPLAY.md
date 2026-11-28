# AirPlay status

**Short version: video plays on the TCL Google TV tested, through the
receiver's play queue. No Apple TV has been tried.**

Video goes out two ways:

- **`/play`** (the AirPlay 1-era endpoint, also on AirPlay 2 Apple TVs). No
  receiver tested so far implements it.
- **Unified media control** (feature bit 38): a play queue. The sender sets
  up a type-130 media-control stream and sends `POST /command` messages
  (`insertPlayQueueItem`, `setRate`, `seek`, `stop`, `playbackInfo`); the
  receiver answers on the event channel. Receivers built on Apple's AirPlay
  receiver SDK, such as the TCL Google TV, have no `/play` and work this way.
  dart_cast switches to it when `/play` answers 404 on a receiver with bit 38.

On the TCL TV (2026-11-28), measured from the positions the TV reports:
HLS plays, pauses, resumes and seeks. An MP4 plays, pauses and resumes; after
a seek the picture carries on (screenshots: 64 s, then 69 s) but the TV keeps
reporting the seek position — its platform-player path, not the HLS one.
Subtitles show for HLS: dart_cast wraps the sidecar into the playlist and
selects the track (`setProperty selectedMediaArray`), since this TV shows
none until the sender picks one. MP4 has no subtitle path on this receiver
(its web app declares sidecar tracks but never reads them), and its subtitle
renderer drops the text after an escaped `<`.

**If you have other hardware — an Apple TV especially — results are very
welcome.** See [Trying it on your own device](#trying-it-on-your-own-device).

## What works

- Device discovery, including correct decoding of the capability bitmask
- Transient pairing (`X-Apple-HKP: 4`) for receivers that allow it (the TCL
  TV does not)
- Video through the play queue on the TCL TV (see above)
- PIN-based HAP pairing (`X-Apple-HKP: 3`) — confirmed on the TCL TV,
  including the check of the receiver's proof
- The encrypted session: pair-verify, RTSP `SETUP` with a live UDP timing
  server, the event channel, `RECORD` and keep-alive — confirmed on the TV

## How the play queue was worked out

The TCL TV's receiver app (`RtkAirPlay.apk`) ships Apple's receiver web app.
Its message handler names every command and field: `insertPlayQueueItem`
with an item `{uuid, mediaType, Content-Location}`, `setRate` with `rate`,
`seek` with a CMTime `time` plus the item `uuid`, `stop`, and
`playbackInfo` requests answered with `rate`, `playbackState`, `position`
and `duration`. The native library carries the client type UUID
`A6B27562-B43A-4F2D-B75F-82391E250194` that the type-130 `SETUP` sends, and
pyatv's open PR postlund/pyatv#2846 uses the same sequence against an Apple
TV and a Samsung Frame.

Earlier findings still hold: `/play`, `/playback-info`, `/rate` and `/scrub`
are 404 on this TV with any credentials, and Apple's QuickTime Player did
not get video onto it either (it negotiated an audio session).

## Devices tested

| Device | `features` | Video V1 (bit 0) | Video V2 (bit 49) | `/play` |
|---|---|---|---|---|
| TCL JX32B / Google TV | `0x000bcf46007f8ad0` | No | Yes | 404 — endpoint absent; **plays through the play queue (bit 38)** |
| Roku Express | `0x038bcf46007f8ad0` | No | Yes | Not tested |
| macOS AirPlay receiver | `0x38174fde4a7fcfd5` | Yes | Yes | Not tested |
| Apple TV | — | — | — | Never tested |

Neither smart TV advertises AirPlay 1 video, and both want PIN-less transient
pairing — which is why the package now picks its protocol version from the
advertised bits rather than probing.

## Trying it on your own device

Other receivers may implement `/play` — an Apple TV is the obvious candidate,
and none has been tested. Two scripts will tell you without guesswork:

```bash
# What the device advertises: capability bits, pairing mode, reachable ports.
# Touches nothing.
dart run tool/airplay_probe.dart

# Full connect → pair → SETUP → play → poll, printing every wire step.
dart run tool/airplay_hardware_check.dart <TV_IP>
```

If `/play` returns 200 on your device, playback should work and I'd be glad to
hear about it — please open an issue with the trace.

## Deeper detail

Raw traces, the receiver's own ADB logs and the full investigation are in
[`specs/2026-07-25-airplay-hardware-results.md`](specs/2026-07-25-airplay-hardware-results.md).

One finding worth flagging for anyone comparing implementations: **pyatv
mis-parses two-part feature strings.** Its `parse_features` concatenates the two
hex strings rather than shifting the upper word by 32 bits, so a device that
omits leading zeros (`0x7F8AD0,0xBCF46`) is decoded 24 bits off and reports no
video support. This package shifts, which matches the value the device reports
for itself.
