# Spec-compliance work: hardware results

Runs of `tool/tv_suite.dart` (plan: `2026-11-15-spec-compliance-tv-test-plan.md`)
on 2026-11-15.

**Device:** TCL Google TV "Living room TV", Android 14, at 192.168.2.17.
Chromecast built in (Default Media Receiver); DLNA renderer is TCL's
`com.tcl.ttvs` (Platinum DMR) handing playback to TCL Media Center.
**Sender:** MacBook Pro on the same Wi-Fi.

PASS/FAIL come from device-reported state, position and volume. LOOK cases
were judged from `adb screencap` screenshots and, where the video plane
matters, from a webcam pointed at the TV (QuickTime camera preview), which
also shows the test pattern's burned-in second counter.

Evidence folders (`build/tv_results/<time>_<sha>/`) are local and not
committed; each holds the session log, TV logcat, 1 Hz device samples and
screenshots.

## Chromecast

Fixes branch at `bd40e2d` (the two cases marked † re-run at `c4261c8` /
`bc45530` after the suite itself was corrected).

| Case | Verdict | Device evidence |
|---|---|---|
| `cc_idle_heartbeat` | PASS | Connected through 45 s idle |
| `cc_mp4` | PASS | 0→9 s; paused 12→12 s; seek 120 → 124, 130 s, playing |
| `cc_local_ts` | PASS | Seek 120 → 125, 131 s, playing |
| `cc_hls_redirect_tags` | PASS | Seek 60 → 65, 71 s, playing |
| `cc_hls_obfuscated` | PASS | Seek 60 → 64, 70 s, playing |
| `cc_hls_fmp4` | **FAIL** | `LOAD_FAILED` — passes on the experimental branch, see below |
| `cc_hls_byterange` | PASS | Seek 60 → 64, 70 s, playing |
| `cc_hls_alt_audio` | PASS | Seek 60 → 64, 70 s, playing. Audio not judged |
| `cc_subtitles_srt` | LOOK ✓ | Camera and screenshots: "42", "*Tom & Jerry* say 1 < 2", "1984", the 14.5–18.25 s cue, each in its window |
| `cc_volume` † | PASS | 0.02 → 0.08 → 0.0 for −0.2 (clamped) |
| `cc_app_closed_on_tv` † | PASS | A second sender's STOP: session reached `disconnected` |

`cc_app_closed_on_tv` first pressed BACK on the remote. On Google TV that
only backgrounds the receiver: it kept sending `BUFFERING` and never closed,
so the case now stops the app from a second sender connection instead.

Experimental branch at `c83ad7b`, run stopped by request after seven cases:
`cc_idle_heartbeat`, `cc_mp4`, `cc_local_ts`, `cc_hls_redirect_tags`,
`cc_hls_obfuscated`, **`cc_hls_fmp4`** and `cc_hls_byterange` all PASS. That
run exercised the LOAD attribution (CC-9), keyframe scan (CO-15) and
segment-extension (CO-19) commits; those three moved to the fixes branch.

## DLNA

Fixes branch at `9b624a5` (final run of the day):

| Case | Verdict | Device evidence |
|---|---|---|
| `dl_mp4` | PASS | 2→13 s; paused 14→14 s; seek 120 → 124, 130 s, playing |
| `dl_srt_sidecar` | LOOK ✗ | Plays; no subtitle shown; TV never requested the subtitle |
| `dl_vtt_sidecar` | LOOK ✗ | Same |
| `dl_latin1_srt` | LOOK ✗ | Same |
| `dl_mkv_embedded_subs` | LOOK ✓ | Camera: embedded cues ("1984", 14.5 s cue) drawn |
| `dl_set_subtitle_midplay` | PASS | Seek 60, switch subtitle: 70 s and playing after |
| `dl_hls_piped_seek` | PASS | 3→14 s; paused 16→16 s; seek 60 → 61, 67 s, playing |
| `dl_hls_byterange` | PASS | Seek 60 → 63, 69 s, playing |
| `dl_hls_alt_audio` | **FAIL** | TV opens it but reports position 0 throughout |
| `dl_volume` | PASS | 0.02 → 0.08 read back, restored |

The same cases on `main` (`fc53c72`) for comparison: `dl_mp4` PASS;
`dl_srt_sidecar` no subtitle; `dl_set_subtitle_midplay` FAIL (restarted at
0 s, 10 s after the switch); `dl_hls_piped_seek` FAIL (the TV reported
STOPPED after 3 s and returned to the home screen).

### What the TV showed that the spec work did not predict

- **Sidecar subtitles cannot reach TCL's player.** The renderer parses the
  first subtitle `<res>` as `MediaMinorURI`, then starts TCL Media Center
  with the video URL alone; its player reports zero subtitle streams. In
  the renderer's code the minor URI is only used for photos
  (`dmrImageMinorUri`). Subtitles embedded in the container do show.
- **The player shows the URL's last path segment as the title** and ignores
  `dc:title`; it does not percent-decode it. Fixed by ending DLNA URLs in a
  URL-safe name built from the title (`e20ef3a`).
- **A piped TS URL with no `.ts` at the end** got a player the renderer
  never registered: position stuck at 0, and Stop/pause/seek ignored (the
  stream kept playing after Stop). With the named `.ts` URL the same stream
  passes every check.
- **Reloads race the player screen.** Stop closes TCL's player screen; a new
  URI ~100 ms later, while it is still closing, got an uncontrollable player
  that also broke the next cast. Fixed by waiting for STOPPED plus a short
  settle before the new URI (`9b624a5`). After a reload the renderer says
  PLAYING at 0 s / 0 s while loading and drops a Seek sent then; the
  deferred seek now waits for a position or duration (`1985f43`).
- Discovery with one socket per interface (experimental) still finds the TV
  from this Mac.

## AirPlay

Not run in the first round. See the second round below.

## Second round (2026-11-28)

Experimental branch at `d3b7151`, run with
`--set=next --quick` (about 8 minutes for 20 cases), then single cases at
full length where quick mode was in doubt. Same TV, same sender.

| Case | Verdict | Device evidence |
|---|---|---|
| `cc_idle_heartbeat` | PASS | Connected through 20 s idle (past the 15 s liveness timeout) |
| `cc_mp4`, `cc_local_ts`, `cc_hls_redirect_tags`, `cc_hls_obfuscated`, `cc_hls_fmp4`, `cc_hls_byterange` | PASS | Each: play, pause holds, resume, seek lands and advances |
| `cc_hls_alt_audio` | PASS | Seek 60 → 62, 64 s, playing. Audio not judged |
| `cc_subtitles_srt` | LOOK ✓ | Screenshots: "*Tom & Jerry* say 1 < 2", "1984" |
| `cc_hls_master_subtitles` (new) | LOOK ✓ | Master playlist + SRT: cues drawn. Same on the fixes branch, so the subtitle-wrapper change shows no difference on this TV |
| `cc_volume` | PASS | 0.01 → 0.08 → 0.0 |
| `cc_app_closed_on_tv` | PASS | Session reached `disconnected` |
| `dl_mp4` | PASS | Full length: seek 120 → 124, 130 s. Quick mode failed it: the TV took 1–2 s to act on Pause, so the quick pause window is now 4 s |
| `dl_mkv_embedded_subs` | LOOK | Plays 20 s |
| `dl_set_subtitle_midplay` | PASS | 71 s and playing after the switch |
| `dl_hls_piped_seek`, `dl_hls_byterange` | PASS | Seek 60 → 61, 63 s, playing |
| `dl_hls_alt_audio` | **FAIL** | Plays with position 2→14 s (it stayed at 0 on the fixes branch). On Pause the TV reconnects to the stream with `bytes=0-`; the piped stream cannot resume at a byte offset, restarts at 0, and the position is lost |
| `dl_volume` | PASS | 0.01 → 0.08 |
| `ap_transient_connect` | FAIL | The TV answers transient pairing with an authentication error. Same on `main`: this TV requires a PIN |
| `ap_pin_start` + `ap_pair` | PASS | PIN shown, read from the screenshot, pair-setup on one connection, credentials stored |
| `ap_verify_and_play` | LOOK | Pair-verify, encrypted session, SETUP, event channel, `/feedback` and RECORD all answered 200. `/play` answers 404: the TV uses AirPlay 2 unified media control, which dart_cast does not implement |

DLNA cases found the TV through discovery, so the per-interface SSDP search
ran on the TV. No experimental change regressed a case that passed on the
fixes branch; all experimental commits moved to `fix/spec-compliance`.

## Next round

Ready to run (`--set=next --quick`, see the test plan):

- `dl_hls_alt_audio` again. The TV's log showed why Pause crashed it: the
  muxed stream carried audio up to 2.11 s ahead of the video, the player
  opened a second reader at another byte offset, could not seek the piped
  stream, and its media service died (SIGSEGV). Audio is now trimmed to each
  video segment's window (measured 0.31 s at most with ffprobe).
- `ap_verify_and_play` through the play queue (unified media control),
  worked out from the TV's own receiver web app.
- `cc_queue_next` / `cc_queue_cancel` for the receiver queue, with
  screenshots near the end of item 1 to see whether the Default Media
  Receiver shows an "Up next" card.
- Needs other hardware: sidecar subtitles and the 406 answers on a Samsung
  or LG renderer; per-interface SSDP on a multi-homed sender.
