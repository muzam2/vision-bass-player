# Handoff — Bass Player

## 0. Start here (the daily loop, as of 2026-11-08 night)

- **Repo:** `~/src/vision-bass-player` on the Linux box (`/home/remoteuser`), remote
  `https://github.com/muzam2/vision-bass-player`, branch `main`. Nothing builds locally; **CI
  is the compiler** (`.github/workflows/build.yml`, runner `macos-15` + latest Xcode, ~25–35 min).
- **Build:** push to `main` (or `gh workflow run build.yml --ref <branch>`), then
  `gh run watch <id> --exit-status`; errors with `gh run view <id> --log-failed | grep error:`.
  Artifact: `gh run download <id> -n BassPlayer-visionos-unsigned-ipa -D <dir>`.
- **Serve + install:** copy the `.ipa` to `~/Downloads/ipa-serve/BassPlayer.ipa`. The LAN
  helper `python3 -I tools/diag_receiver.py --bind 192.168.0.191 --port 8799 --dir ~/Downloads/ipa-serve`
  serves it; on the headset: Safari → `http://192.168.0.191:8799/BassPlayer.ipa` → Download →
  SideStore (Vision Pro build 0.7.2 from `muzam2/SideStore`, release `visionos-0.7.2-signin`)
  → My Apps → "+" → pick the file. Same bundle id, data preserved. SideStore refreshes the
  7-day signature itself. (The ported iloader at `~/src/iloader-vp` still works as a fallback.)
- **Logs:** the headset streams its log live (Settings → Diagnostics → "Stream log live to
  computer", remembered across launches) into `~/Downloads/ipa-serve/logs/live-Apple_Vision_Pro.log`;
  `tail -f` it while the owner tests. App lines are `category | message`; KSPlayer's are `ks:`.
- **Owner's constraints:** no Mac, free Apple ID, Plex token never printed, no PHI in chat,
  don't fork public repos on his behalf without asking (§1).

**Code audit, 2026-12-24 (branch `fix/full-codebase-audit`):** all first-party Swift, the Remote
Play bridge, the firmware and our KSPlayer changes were read end to end. Everything below is from
reading the code; **none of it has been tried on the headset, the Apple TV or the board yet.**
- *Build:* `MTLFXSpatialScaler` needs tvOS **27.2** in the current SDK (was guarded with 27.1).
- *Cinema:* with auto-open on, leaving the cinema opened it again; coming back to the window
  fetched a new link and could restart a debrid/YouTube film; Bass lead changes were ignored while
  no player window existed (`PlaybackController.followLead` now applies them); the smooth recentre
  cancelled itself.
- *Playing the same item again* while its window is open (from the start, another version, after an
  error or the end) did nothing on visionOS: `LibraryStore.needsRestart` + `restartCounter`.
- *Sync test in the app:* its thump left 100 ms earlier than a film's bass does (the mixer tap hands
  over 100 ms at a time), so the lead tuned with it was about 100 ms short. A lead found with the
  calibration *videos* was always right. The 100 ms is derived from the buffer size, not measured.
- *SMB bridge / YouTube proxy:* the loopback server comes back on the same port after the system
  closed its socket, so URLs a player already holds keep working.
- *Sources:* cancelled requests are no longer shown as errors; Plex sign-in survives a 429/5xx while
  polling; switching Plex server clears the old server's items; Jellyfin's `mov,mp4,…` container
  lists count as MP4; a torrent item without a debrid service uses the addon's own link or says why
  not; `smb://` links from outside are refused (FFmpeg has no SMB); a series' "Continue" button
  goes on after a finished episode instead of offering it again.
- *Loads owned by a view:* SwiftUI cancels `.task`/`.refreshable` work when a tab changes state (seen
  on tvOS: the Nuvio tab stayed empty). Library, shelf, Nuvio and YouTube home loads now run in their
  own task; before, a Plex or Jellyfin library cut off after page 1 looked complete.
- *Language matching:* a track with a known language code is judged by the code, and short codes
  match whole words only ("ita" used to match "Digital").
- *Remote Play:* a cancelled connection no longer overwrites the state of the next one; the films'
  sub level is restored if the app was killed during a game; renaming a console works.
- *Receiver:* a device without our service is retried every 5 s instead of in a tight loop; the
  firmware's dropped-packet count ignores sequence restarts.
Known and left alone: opening a second, different item leaves the first player window behind as a
black one; the AVPlayer backend has no resume or progress reporting.

Last updated 2026-11-08 (v0.2.x on `main`). Compiles for visionOS and tvOS. **Installed on the
owner's Vision Pro on 2026-11-08** (see §1 for the sideloading route). First run found three
breakages, all fixed on `main` the same day: Plex ("server with the specified host name could
not be found" = the home router's DNS-rebinding protection refusing `*.plex.direct`; app now
probes every address incl. a plain `http://IP:port` twin, and the router got a `plex.direct`
exception), NAS (a host-only SMB address listed nothing: shares came back as their own entry
type and were filtered as non-video files), YouTube ("unexpected response": the anonymous
Trending page is gone, and the search box only existed once a list had items). The UI was then
rebuilt around tabs (§2).

**Receiver, 2026-11-20:** the ESP32-A1S (ES8388) arrived and runs the firmware. Flashed from the
owner's Windows PC (COM3, CP2102; PlatformIO and esptool are installed there). The first CI image
reboot-looped in `NimBLEDevice::init` (risk 11 has the cause and fix). With the fix the board
boots, advertises as BassSub and plays PC-sent test audio (the app's wire format, via
`tools/receiver_test.py`) through the line out into the owner's sub: tones and thumps heard, no
packets dropped. With the default 60 ms buffer one PC-driven run underran mid-stream; with
Receiver delay 80 ms it did not. **Still untested: the headset or Apple TV as the sender.**
Full record, crash log and repeat steps: `docs/RECEIVER-BRINGUP.md`.

**Headset as sender, first try 2026-11-20:** the Vision Pro found BassSub, connected and the tap
ran (bass peak up to −3 dB), but the owner heard no bass. The log showed `sent 407 dropped 1628`:
exactly one packet sent per tap buffer. The engine tap delivers 100 ms buffers (4800 frames at
48 kHz), so `BassExtractor` emits five packets back to back, and `canSendWriteWithoutResponse`
goes false after the first write until CoreBluetooth's delegate has run on the same queue. The
receiver got 20 ms of audio every 100 ms. Fix (branch `fix/ble-send-pacing`): `BassLink` queues
packets and a 20 ms timer sends them one at a time, with `peripheralIsReady` draining any
backlog; the 10 s log line now adds `queue peak` and the receiver's buffer / underruns / dropped.
The pacing puts about 80–100 ms into the bass path, so expect Bass lead near 180 ms (estimate).
**Not yet confirmed on the headset.**

**Judder (analysed 2026-11-20 from the live log, all sessions since 2026-11-08):** KSPlayer's
`drop next frame` warnings are not a decoder problem. At every drop 12–16 decoded frames were
queued, hardware-decoded Plex/Jellyfin/H.264 content drops too, and the same 1440p60 VP9 format
also plays for minutes with none. The frame loop (`MetalPlayView.renderFrame`, a `CADisplayLink`
on the main run loop) shows at most one frame per tick, so at 60 fps a missed tick is a lost
frame once the lag reaches four frames (`KSOptions.videoClockSync`). Two patterns: (A) 60 fps
video, 2.1–2.7 drops/s, 0.07–0.08 s late, phase-locked to a 0.5 s period (concentration
0.97–0.99 over four sessions) = `FFmpegSession.poll`, which assigned four `@Published`
properties every time and so redrew everything observing the session; (B) 2026-11-20 only,
windowed playback after 22:02: up to ~18 drop events/s, runs of 170–296 late frames, lag
growing past 1 s, 24/30 fps content affected too, clean in the cinema (no windows). Cause of
(B) not established; new that day were the BLE link publishing counters and receiver status to
the UI (~6/s, `BassLink` is an `@EnvironmentObject` of RootView and the player) and live log
streaming. Branch `fix/judder-measure`: the poll publishes only on change, the bass level moved
to `BassMeter` (only `BassTapLabel` redraws), and a `render:` log line every 10 s gives ticks/s,
the link's refresh rate, longest gap between ticks, frames shown/dropped and the poll's cost.
**Read those lines before changing anything else**; if (B) persists with long gaps, split
`BassLink`'s fast counters into their own object the same way.

**First measurements, 2026-11-20 23:29–23:47 (build `c7e0418`).** Cinema: 68–83 ticks/s,
0 dropped at 30 and 60 fps. Window, 4K 30 fps: 56–61 ticks/s with a ~95 ms gap in every
10 s, 0 dropped (the same video dropped ~255 events/min before). Window, 1440p60: **20–40
ticks/s falling over three minutes, gaps of 250–350 ms, ~30 of 60 frames dropped every
second, A/V sync sliding to −8 s**, with the decoded queue full (12–13) and the tick itself
taking ~1 ms. So the display link's callback is being starved or not delivered, not slow.
Branch `fix/judder-round2` removes the three things known to run on or block the main thread
at a steady rate: `BassLink`'s counters move to `BassLinkStats` (views wrap them in
`BassStatsReader`), `DiagLog.write` hands lines to a queue instead of taking its lock on the
caller's thread, and KSPlayer no longer logs a line per dropped frame from the frame loop.
The `render:` line gains the number of gaps over 25 ms and a main-thread probe (a block
queued every 20 ms from another thread: worst wait and how many waited over 50 ms). **If the
probe shows short waits while ticks stay sparse, the display link itself is being throttled
and the frame loop has to move off it** (enqueue frames ahead with timestamps on the display
layer's timebase, or run the link on its own thread).

**Headset results, night of 2026-11-20 to 21 (build `8045ac0`, all merged to `main`).**
- *Bass:* the Vision Pro as sender works. The owner hears it; ~10,000 packets per video sent,
  0 dropped, send queue peak 5–8, receiver buffer 40–80 samples, 0–2 underruns a minute (raise
  Receiver delay 20–40 ms if gaps are audible). The receiver's `dropped` figure jumps when a new
  stream starts (sequence restarts at 0, 16-bit counter); it is steady during a stream.
- *Judder:* 1440p60 VP9 in a window went from 20–40 display-link ticks/s and half the frames
  lost to 89.9 ticks/s, no gap over 25 ms, 600 of 600 frames, 0 dropped, main-thread waits of
  2–10 ms. The cause was the app starving its own main thread; the three round-2 changes went
  in together, so which mattered most is unknown. Research report with a prioritised redesign
  (timestamped enqueue-ahead off the main thread, as Apple documents and VLC 4 does):
  `/home/remoteuser/reports/visionOS video player judder.md` on the Linux box, notes beside it
  in `research_notes/`. Its recommendation 3 is built on branch `frame-pacing-timestamped` (below).
- *YouTube freeze:* a real reset at 00:07:50 was recovered by the watchdog's reopen: picture
  stopped 00:08:23.9, reopen at 00:08:27.5, playing again 1.4 s later, bass tap survived, no
  repeat for the remaining four minutes. Seeking never recovers this state (the owner's manual
  seeks and three automatic ones all failed on the earlier build). **Layer 1 (HTTP resume) has
  never fired** in two resets although the log proves the options reach nested opens
  (`nested open N with reconnect options: manifest.googlevideo.com`), so googlevideo's segment
  replies are evidently not treated as resumable; the real cure would be patching `hls.c` to
  retry a segment whose read fails instead of moving on.
- *Not exercised:* a reset on the audio connection; Apple TV with any of this.

**Timestamped frame pacing (branch `frame-pacing-timestamped`, 2026-11-21; built, NOT merged,
NOT yet run on the headset).** The report's recommendation 3 for the flat window, as a second
mode next to the display-link loop, off by default.
- *Switches* (Settings → Diagnostics): **"Timestamped frame pacing"** (`diag.timestampedFrames`,
  persisted; `FFmpegSession.applyFramePacing` applies it at every 0.5 s poll, so it also works
  on a film that is playing) and **"Stall test (blocks the main thread)"** (200 ms every 2 s
  while playing; lives in memory only in `MainThreadStallTest`, so it is off at every launch).
- *How it works* (`Vendor/KSPlayer/.../MEPlayer/TimestampedVideoPresenter.swift`, read its
  header): a pump on its own serial queue (`bassplayer.frame-pump`, a 5 ms timer while
  playing) pops decoded frames in order from KSPlayer's frame queue, wraps each with its media
  timestamp and no display-immediately attachment, and enqueues it on the display layer's
  `sampleBufferRenderer` once it is due within 150 ms. It stops when the renderer says
  `isReadyForMoreMediaData == false`. A frame more than one frame duration late when it
  reaches the pump is dropped (VLC's rule), except one every 0.25 s so a slow decoder still
  shows a picture. The layer's `controlTimebase` (host clock underneath) is the pump's: it is
  anchored to the audio clock less `videoDelay` at every start, then kept there by trimming
  its rate (average of the error over 0.5 s, 2 ms dead band, time constant 1.5 s, at most
  3 %); only an error of 100 ms or more sets the time outright ("resync"). Pause = rate 0;
  seek = flush + anchor again at the next start; playback rate = timebase rate;
  `KSPlayerLayer.reopen()` = new frame source, flush, anchor again; stop = flush with the image
  removed.
- *The clock.* KSPlayer writes its audio clock through the main thread. `MEPlayerItem.setAudio`
  now also stores each reading (media time, `CACurrentMediaTime()`) in a small ring under an
  unfair lock, on the audio render thread itself; the pump reads only that. Nothing the pump
  needs is updated by the main thread.
- *Fallback.* The display-link loop runs, exactly as before, when the switch is off, while the
  cinema screen is open (it is fed through `frameSink`, which only the loop calls), and for
  streams whose frames the layer cannot take: Dolby Vision profile 5 (Metal shader) and
  software-decoded 10-bit planar video (`PixelBuffer`, e.g. VP9 profile 2). The pump leaves
  the first such frame in the queue and `MetalPlayView` switches back for the rest of the
  item. The log says which: `frame pacing: timestamped` or `frame pacing: display link (…)`.
- *Reading the log.* `render:` lines now start with the mode. Display link:
  `render: mode display-link · N ticks … · N frames shown · N dropped …` (as before).
  Timestamped: `render: mode timestamped · N enqueued in 10.0 s (60.0/s) · lookahead A–B ms ·
  pump: N late dropped, … not ready N, longest gap N ms · system: N frames, N dropped, N
  corrupted, frame delay ±N ms · renderer rendering, N flushes, N timeline resets · clock:
  audio, N readings, error mean ±N ms, worst ±N ms, N trims up to N %, N resyncs · rate 1.000 ·
  main thread: … · stall test: N × 200 ms`. "system:" is `AVVideoPerformanceMetrics` as changes
  since the previous line.
- *The acceptance test, still to do on the headset:* 60 fps video in a window, stall test on.
  Display link first: expect `frames shown` well under 600 and `dropped` above 0 per 10 s.
  Then switch timestamped on (no restart needed): the design holds if `enqueued` stays near
  600, `system: … dropped` stays 0 or near it and `frame delay` stays small while
  `main thread: worst wait` shows about 200 ms. If the system drops frames during stalls
  anyway, presentation on visionOS depends on the app's main thread after all and the next
  step is a dedicated render thread (report item 4), not more tuning here. Also listen for
  lip sync and Bass lead: they should be unchanged between the modes.
- *What CI showed:* see §4 risk 14. Smoothness, audio sync and stall immunity are untested.

**PlayStation Remote Play (branch `feature/remote-play`, 2026-11-27; visionOS + tvOS green in CI, simulator screenshots taken, NOT yet run on
the headset).** New **PlayStation** tab. The owner's PS5 is jailbroken; he wants no PSN at all.
- *Core:* `Vendor/ChiakiCore` = chiaki-ng's `lib/` (AGPL-3.0 + OpenSSL exception) vendored by
  `tools/vendor_chiaki.sh` (commits in `UPSTREAM`; never edit `vendor/` by hand, re-run the
  script). Left out: `remote/holepunch.c`, `aia*.c` (PSN, curl/json-c/miniupnpc/libevent) and the
  FFmpeg/Pi decoders; `stubs/psn_stubs.c` provides the symbols `session.c` references (never
  reached: `holepunch_session` is always NULL). `takion.pb.{c,h}` are pre-generated with nanopb.
  OpenSSL 4.0.3 (`libcrypto`) and Opus come from FFmpegKit's xcframeworks; their headers sit
  inside the framework slices, so `Package.swift` passes `-I` to the device slice (absolute path
  from `#filePath`). Checked on Linux: all 41 OpenSSL/Opus symbols chiaki needs exist in
  FFmpegKit's static libs; the core + bridge build and run under ASan (init, probe, regist
  start/cancel, session start/stop against 127.0.0.1).
- *Bridge:* `bridge/include/ChiakiBridge.h` is the only header Swift sees (`import ChiakiCore`):
  `rp_regist_*` (PIN + 8-byte account ID → regist key + rp key), `rp_wakeup`, `rp_probe`
  (unicast discovery on 9302 and 987: visionOS blocks broadcast without Apple's multicast
  entitlement, which a free Apple ID can't get, so consoles are added by IP), `rp_session_*`.
- *Swift (`BassPlayer/RemotePlay/`):* `RemotePlayController` (app-wide, like
  `PlaybackController`) owns consoles (keychain, `RemotePlayVault`), pairing, wake-then-connect
  and the session. `RemotePlayVideoDecoder`: Annex-B → AVCC, VideoToolbox synchronous decode on
  chiaki's video thread (a failed frame returns false → chiaki asks for a keyframe), frames to
  `RemotePlayFrameSink` → the window's `AVSampleBufferDisplayLayer` (display immediately) or,
  while `cinemaShowing`, newest-frame-only to `ImmersiveScreenBridge.pushFrame` on main.
  `RemotePlayAudio`: Opus PCM → jitter ring (start 40 ms, trim above 160 ms) →
  `AVAudioSourceNode`; mixer tap → `BassExtractor` → `BassLink` (no lead: game bass is ~100 ms
  late). `RemotePlayInput`: GameController → `rp_controller_state` from the value-changed
  handler on its own queue; PS/Create/Options have `preferredSystemGestureState = .disabled`;
  rumble via two CHHaptic continuous players; DualSense trigger effects 0x21/0x25/0x26 mapped to
  `GCDualSenseAdaptiveTrigger` modes (approximate). Motion is off by default (axes unverified).
- *Payload pairing:* `PayloadPairing` downloads `rp-get-pin.elf` from idlesauce's latest
  GitHub release (the repo has no licence, so it is not bundled), sends it over TCP to 9021 and
  parses `Pin code: 1234 5678` / `Account ID: <base64>` from the loader's stdout on the same
  socket; the socket stays open until pairing finishes (the payload keeps the PIN valid).
  **On firmware 13.40 this payload fails** ("process received signal 17 but SIGTRAP was
  expected" — its ptrace call into ShellUI is refused, rebuilt or not). The owner's PS5 was
  paired with francoataffarel/ActRemoteLink's `pin` payload instead (libSceRemoteplay, no
  ptrace; PIN printed and shown as a notification) and the PIN entered by hand. The released
  OffAct also crashes on 13.40; a rebuild against the current ps5-payload-dev toolchain works.
- *First run on hardware (2026-11-28/29, PS5 13.40, PR #1):* audio was choppy because
  `ChiakiSession` wrapped only `frames` Int16s of the stereo PCM (chiaki's count is per
  channel) — half of every packet reached the ring buffer; fixed. The controller's PS button
  opens the visionOS menu whatever `preferredSystemGestureState` says, so the stream strip and
  the cinema panel have an on-screen PS button. `RemotePlayUpscaler` (MetalFX spatial, 4K,
  SDR → BGRA/709, HDR → ARGB2101010 BT.2020/PQ; Core Image flipped vertically into the Metal
  texture, output colour-tagged) works on device for SDR; HDR not yet seen on hardware.
  Open: games react to a thumb resting on the touchpad (diagnostic logging of touchpad clicks
  and touches is in), and the app's wake-from-rest didn't wake the console (check the PS5's
  rest-mode network settings first).
- *Windows:* stream window `RemotePlayWindow.id`; closing it (scene disconnect) ends the
  session unless `cinemaShowing`. Cinema: the window's Cinema button opens the space and
  dismisses the window; `ImmersiveScreenModel.noteClosed` calls
  `RemotePlayController.noteCinemaClosed`, which reopens it. The cinema's own control panel still
  shows film controls (inert during Remote Play). `.handlesGameControllerEvents(matching:
  .gamepad)` on the stream window and the cinema space (visionOS 2+ otherwise routes the
  controller to system UI); Info.plist has `GCSupportsControllerUserInteraction` + ExtendedGamepad.
- *Log:* category `rp` (app) and `chiaki` (core). A `stream:` line every 10 s: size, codec, fps,
  decoded/failed/lost, audio buffer, underruns, trims, frames sent to the cinema.
- *First headset test:* add the PS5 by IP → payload pairing → Play. Check the `chiaki` lines for
  the handshake, then `decoder ready`, then `stream:` fps near 60 and `failed` flat.

## 1. The owner and their constraints

- Physician, hobbyist developer, comfortable with Linux, Docker, PlatformIO, OpenWrt.
- Has: Apple Vision Pro, Apple TV 4K, a powered subwoofer, Jellyfin and/or Plex and a NAS at
  home, Windows PCs with Chrome (Claude in Chrome is connected on two of them), uses Claude
  mostly on the phone.
- **No Mac.** All Swift builds happen in GitHub Actions. Sideloading is wireless with a free
  Apple ID. Do not propose TestFlight, a paid developer account or anything needing Xcode on
  their desk.
  **Vision Pro route that actually works (2026-11-08):** stock iloader can't see a Vision Pro
  (usbmuxd only). rebelancap's `visionos-tunnel` fork can (mDNS + RemotePairing tunnel) but its
  old sign-in library (isideload 0.3.17) is rejected by Apple (HTTP 503, then `-80045` for any
  Apple ID; not throttling). The owner's Linux box runs a **local port of that transport onto
  iloader 2.4.1** (`~/src/iloader-vp`, branch `vp-on-2.4.1`, built with Tauri; see the
  Claude memory note "vision-pro-sideload-iloader-port"). Pair once via Settings → General →
  Remote Devices (6-digit code), sign in, then **Import IPA** installs over Wi‑Fi.
  **SideStore for Vision Pro 0.7.0 also gets `-80045` at sign-in** (AnisetteKit hard-codes a
  Mac client identity). A fixed build exists: `muzam2/SideStore` release `visionos-0.7.1-signin`
  (branch `visionos-signin-fix`; identity taken from the anisette server's `/v3/client_info`,
  `adi.pb` re-provisioned automatically; CI workflow `visionos.yml`, no secrets). The iloader
  port's "Install SideStore" installs it. **Not yet tested on the headset**: if its sign-in
  works, 7-day renewals happen on-device; otherwise re-run Import IPA from the box. Apple TV:
  atvloadly (untested so far).
- Is ordering an **ESP32-A1S Audio Kit** (ES8388). Firmware target `esp32-a1s` is primary;
  `esp32dev` + PCM5102A is the alternative.
- Prefers blunt, concrete answers; happy to be told "that can't work and here's why". Asks
  "why not X?" and expects a real reason; correct yourself openly if you were wrong (that
  happened once with MVC, see §4).

## 2. What exists

Repo: `muzam2/vision-bass-player` (public). Tag/release creation was not possible from the
original session, so IPAs and firmware are **Actions artifacts** until someone pushes a `v*` tag.

```
project.yml                     XcodeGen spec: BassPlayer (visionOS 2) + BassPlayerTV (tvOS 18), same sources, KSPlayer from Vendor/
Vendor/KSPlayer                 KSPlayer GPLv3 source, vendored + patched (see §3). UPSTREAM_COMMIT = base commit
Vendor/FFmpegKit                Local FFmpegKit package: generated Package.swift → release zips (RELEASE_TAG, checksums.json); ffmpeg-build/ = our own FFmpeg build: patches, configure line, scripts (see §3)
Vendor/FFmpegKit-patches        Upstream FFmpeg fixes backported into Libavformat (6.1.4 era; retired by FFmpegKit 9)
Vendor/AMSMB2                   libsmb2 + Swift wrapper (4.0.3, LGPL-2.1), vendored only to make the product static
BassPlayer/App                  App entry (main window, player window on visionOS, ImmersiveSpace), AVAudioSession, FFmpegConfig.apply(); DemoData (BASSPLAYER_DEMO=1 sample content for simulator screenshots)
BassPlayer/Media                MediaItem (server-agnostic, Codable), MediaSource, StereoFormat, ScreenProjection, LibraryStore (settings, overrides, recents, progress)
BassPlayer/Jellyfin             Password auth, movies+episodes, direct/transcode URLs, external subs, resume, progress reporting
BassPlayer/Plex                 plex.tv PIN auth, resource discovery, per-server token, direct-play, external subs, resume, timeline reporting
BassPlayer/YouTube              InnerTubeClient (search/trending/player with client fallbacks), SponsorBlockClient, YouTubeClient
BassPlayer/NAS                  NASClient (SMB via FFmpeg avio, WebDAV PROPFIND + HTML index), Keychain, NASBrowserView
BassPlayer/Player               PlayerView (resolve → backend switch, 3D/projection pickers), FFmpegPlayerView + FFmpegSession, AVPlayer fallback
BassPlayer/Audio                BassExtractor (DSP), BassEngineTap (AVAudioEngine tap + lead delay), BassTapProcessor (MTAudioProcessingTap)
BassPlayer/BLE                  BassLink: CoreBluetooth central, config/status characteristics
BassPlayer/Immersive            visionOS-only: model, flat/curved/VR meshes, ScreenTextureFeeder, ImmersiveScreenView, StereoScreen.usda
BassPlayer/Views                RootView (TabView .sidebarAdaptable: Home/Jellyfin/Plex/YouTube/NAS/Settings), HomeView, LibraryGridView (Home rows of `Shelf`s + "See all" `ShelfGridView`, Library poster grid + search/filter), YouTubeView (search bar always present), SettingsView, PlayerScreen (player window / fullScreenCover), Cards (PosterCard, VideoCard, Artwork placeholder, Metrics)
firmware/esp32-bass-receiver    PlatformIO; NimBLE GATT server, 2-device arbitration, jitter buffer, drift control, I²S, ES8388 init
.github/workflows/build.yml     visionOS + tvOS unsigned IPAs (matrix), FFmpegKit zips fetched + checksum-verified, SPM cache, "FFmpeg: linked" check
.github/workflows/ui-screenshots.yml  Simulator builds (visionOS + tvOS), launches each screen with demo data, uploads PNGs (artifact screenshots-<os>)
.github/workflows/ffmpegkit-build.yml  Compiles FFmpeg (n9.1) for the five slices with FFmpegKit's configure line + patches, checks it against the 9.0.2 binaries, publishes release RELEASE_TAG once (§3 "FFmpeg 9.1")
.github/workflows/ffmpegkit-repack.yml  Repackages a stock FFmpegKit tag (9.0.2) as visionOS + tvOS zips; its release is the base of ffmpegkit-build.yml
.github/workflows/ffmpegkit-backports.yml  (retired, 6.1.4 era) Rebuilds mov.o+hls.o with the patches, re-zips FFmpegKit, publishes release RELEASE_TAG once
.github/workflows/firmware.yml  Both ESP32 envs, uploads .bin + bootloader + partitions
docs/SETUP-GUIDE.md             End-user step-by-step (hardware, flashing, sideloading, sources, tuning)
docs/RECEIVER-BRINGUP.md        First power-on of the A1S (2026-11-20): boot-loop crash, cause, fix, what was tested on hardware
tools/receiver_test.py          Test the receiver from a computer: serial boot log, BLE scan, tone / thumps through the sub
```

### Server Home rows (2026-11-13, `Media/Shelf.swift`)
The Plex and Jellyfin tabs open on native-app-style rows. Each client has `shelves`,
`loadShelves()` (all rows in parallel; a failing row is logged as `plex|jellyfin` and
omitted) and `shelfItems(kind, limit:)` (24 for the row, 300 for See all).
- Plex: Continue Watching = `/hubs/continueWatching?count=` → fallback `/library/onDeck`
  (first one with playable items); the rest are `/library/sections/<k>/all` with `sort=`
  `addedAt:desc`, `episode.addedAt:desc` (shows; falls back to `addedAt:desc`),
  `originallyAvailableAt:desc` (type 1 / type 4) and `lastViewedAt:desc` (unviewed dropped),
  merged across sections by that date. Plex has no separate Up Next (it is in On Deck).
- Jellyfin: `Users/<id>/Items` with `Filters=IsResumable` / `IsPlayed`, `SortBy=DatePlayed`,
  `DateCreated`, `DateLastContentAdded` (series), `PremiereDate` + `MaxPremiereDate=now`;
  Up Next = `Shows/NextUp` minus anything already in Continue Watching.
- Rows refresh after a `.stopped` report (`LibraryStore.report`) and when the tab reappears
  after 60 s. Cards use `displayProgress` (local position, else the server's resume point).
- `MediaItem.artURL` (episode still / backdrop) and `showTitle` were added; episode
  `posterURL` is now the **series** poster (Plex `grandparentThumb`, Jellyfin
  `Items/<SeriesId>/Images/Primary`); `EpisodeCard` uses `artURL`.
- **Unverified against a real server** at the time of writing: the Plex hub endpoint and
  `episode.addedAt` sort are the likeliest to differ by PMS version; each has a fallback.

### Data flow
1. A source client builds `MediaItem`s: `directURL` (original file; FFmpeg), `avPlayerURL`,
   detected `stereo` / `projection`, `subtitleURLs`, `serverResumeSeconds`. YouTube items
   have `needsResolve = true`; `LibraryStore.resolve` fetches fresh stream URLs at play time.
2. `LibraryStore.effectiveBackend(for:)`: FFmpeg by default; AVPlayer for MV-HEVC; FFmpeg
   forced for NAS. `url(for:)` picks accordingly.
3. `FFmpegPlayerView` shows `KSVideoPlayerView`; `FFmpegSession` polls every 0.5 s for the
   `KSMEPlayer`, attaches `BassEngineTap` to `AudioEnginePlayer.engine.mainMixerNode`, applies
   the one-eye crop, tracks progress, skips SponsorBlock segments, fires the sleep timer and
   reports `finished` for autoplay.
4. `BassExtractor`: mono or LFE channel → 4th-order Butterworth 120 Hz → decimate to 1 kHz →
   Int16 → 47-byte packets (magic 0xB5, u16 seq, u32 ms, 20 samples) → `BassLink.send`.
5. Firmware: ring buffer (target 60 ms + extraDelay), ×8/×16 linear upsample, I²S. Two
   connections allowed; the connection currently sending owns playback (1.5 s idle → takeover).
6. `ImmersiveScreenBridge.shared` carries `pushFrame` (set by the cinema screen while open),
   `stereoFormat`, `projection`, `avPlayer`. `FFmpegSession` installs a `frameSink` on
   KSPlayer's `MetalPlayView` and pushes every frame (DoVi P5 colour-mapped first).
   `ImmersiveFrameFeed` turns frames into `CMSampleBuffer`s tagged with Apple Projected Media
   Profile extensions (`viewPackingKind` side-by-side / over-under, `projectionKind`) and
   enqueues them on an `AVSampleBufferVideoRenderer`; a `VideoMaterial(videoRenderer:)` on the
   flat/curved/VR mesh renders them — stereo per eye and HDR handled by the system (the approach
   OpenImmersive ships with). Software frames (VP9) are repacked to NV12/P010 by two compute
   kernels (`FrameConvert.metal`). MV-HEVC uses `VideoPlayerComponent`.
   Before 2026-11-08 this was CoreImage → `DrawableQueue` → hand-written shader graph, which
   showed a magenta (failed-material) box on the headset.

### Persisted settings
Backend, show episodes, resume, autoplay next, Jellyfin creds, Plex token/server/server-token,
timestamped frame pacing (`diag.timestampedFrames`; the stall test is deliberately not persisted),
NAS shares (+Keychain passwords), YouTube SponsorBlock + max quality (`yt.maxHeight`) + HDR (`yt.preferHDR`) + visitor id (`yt.visitorData`), receiver extra delay (0–400 ms, sent
to firmware), bass lead (0–300 ms, FFmpeg only, `bass.leadMs`), mute, per-item stereo and
projection overrides (`stereo.<id>`, `proj.<id>`), positions (`pos.<id>`), recents, immersive
width / distance / height (absolute metres above floor) / tilt / yaw / curve / full-immersion /
room dim / flipV / HDR / brightness / contrast / saturation / HDR boost.

## 3. Vendored KSPlayer patches (keep when pulling upstream)

- `MEPlayer/DoviMetadata.swift` — Dolby Vision RPU → flat float array (reshaping curves,
  matrices); built in `FFmpegDecode` from `AV_FRAME_DATA_DOVI_METADATA`; attached to
  `VideoVTBFrame.dovi`.
- `Metal/Shaders.metal` — `displayDoviNV12Texture` / `displayDoviYUVTexture` (profile 5
  mapping, output PQ BT.2020). `Metal/DisplayModel.swift` + `Metal/MetalRender.swift` select
  them and pass the metadata (`setFragmentBytes`, index 3). `MetalRender.render(into:)` and
  `Metal/DoviFrameRenderer.swift` expose the mapping for the immersive screen.
- `MEPlayer/MetalPlayView.swift` — forces the Metal path for P5 frames, PQ colour space,
  `currentFrame` (public), `contentsCrop` (one-eye display for packed 3D).
- `MEPlayer/NetworkDirectory.swift` — `avio_open_dir` wrapper for SMB listing.
- `MEPlayer/MetalPlayView.swift` — `frameSink` (every rendered frame, hardware or software, with
  its time) for the immersive screen; plus the Dolby Vision / `contentsCrop` changes below.
- `MEPlayer/Filter.swift` — remembers a failed `avfilter_graph_config` and passes frames through
  (upstream re-fed the half-built graph on the next frame → SIGSEGV in `config_props`; this was
  the first on-device crash, reproduced in the simulator by the E2E Plex test); rebuilds the
  graph cleanly on retry.
- `Package.swift` — tests removed; FFmpegKit comes from the local `../FFmpegKit` package.
- `MEPlayer/MEPlayerItemTrack.swift`, `MEPlayer/Model.swift` (2026-11-21) — seek epoch on
  packets; the decode thread keeps the packet that arrives while a flush is pending instead of
  dropping it (the keyframe after a seek; found with a decode-thread trace on the headset: 6 of
  22 seeks hit it, and all 22 then played).
- `Metal/MetalRender.swift` (2026-11-21) — shader library from the package bundle first (the
  main bundle's library is the app's `FrameConvert.metal`); the HDR VP9 crash on the headset.
- `MEPlayer/AudioEnginePlayer.swift` (2026-11-21) — mixer → lead delay → output wired at the
  output's hardware rate, not the source's.

Timestamped frame pacing (2026-11-21, branch `frame-pacing-timestamped`; every change is
marked "Bass Player patch" in the source):
- `MEPlayer/TimestampedVideoPresenter.swift` — **new file**: the pump, the audio-following
  timebase, `TimestampedPresentationStats`.
- `MEPlayer/MetalPlayView.swift` — `PresentationMode` (`requestedPresentationMode`,
  `activePresentationMode`, `presentationFallbackReason`), hand-over between the loop and the
  presenter, `takeTimestampedStats`, `framesHandedOver`, `playbackRate`, `timelineWillJump`;
  state shared with other threads moved into `MetalPlayViewShared` (lock); the layer's
  immediate timebase factored into `AVSampleBufferDisplayView.makeImmediateTimebase()`.
- `MEPlayer/MEPlayerItem.swift` — `audioClock`, `videoClock`, `isAudioStalled` behind
  `clockLock`; the audio clock ring written in `setAudio` on the audio render thread;
  `getVideoOutputRender(mayFinish:where:)`, `audioClockSamples(after:)`, `setVideoEnqueued`.
- `MEPlayer/Model.swift` — those three in `OutputRenderSourceDelegate`, `AudioClockSample(s)`,
  `UnfairLock`.
- `MEPlayer/KSMEPlayer.swift` — passes `playbackRate` and the start of a seek to the view;
  leaves the layer's control timebase alone while the pump owns it.
- `AVPlayer/KSOptions.swift` — `videoDelay` behind a lock (read by the pump).
- `MEPlayer/VideoFrameTransform.swift` (new) — app hook over every hardware frame as it leaves
  the decoder; called in `MEPlayerItemTrack` before the frame joins the output queue (decode
  thread), so the window, the cinema frame sink and the timestamped pump get the adjusted frame
  with no display-time work. (It first ran in `MetalPlayView.draw`: ~5 ms per frame on the main
  thread and a worse start-up stutter when the cinema opened.) Bass Player's picture adjustment
  (`Player/PictureAdjustments.swift`) installs it at launch.

### FFmpegKit (Vendor/FFmpegKit)
**Current (branch `ffmpeg-9.1`, 2026-11-21): FFmpeg n9.1 compiled by our own workflow, release
`ffmpegkit-9.1-vt1`; see "FFmpeg 9.1" below.** The rest of this subsection is the history
that build stands on, oldest setup last.

**What "stock" means here.** FFmpegKit never shipped plain FFmpeg: "stock FFmpegKit 9.0.2 =
FFmpeg 9.0.2" in this file and in CLAUDE.md means FFmpeg `n9.0.2` **plus FFmpegKit's 13 FFmpeg
patches** (`Plugins/BuildFFmpeg/patch/FFmpeg` at its tag): VideoToolbox session-error and
Metal-compatible buffers, HLS probing without the extension/MIME check, an AC-4 decoder,
TrueHD single-substream layout, H.264 always re-negotiating the pixel format in
`h264_init_ps`, Matroska cues parsed at open (option `cues_parsing_deferred`), WAV empty
LIST tag, `ff_dec_init` rename, an HTTP `redirects_expires`
option, extra exported symbols (`ff_dovi_*`, `ffurl_*`, ...), hlsenc without `+dash`, TLS
verification off by default, DASH seek arithmetic. Our 9.1 build carries the same 13.

**Branch `ffmpegkit-9` (2026-11-08): stock FFmpegKit 9.0.2 = FFmpeg 9.0.2.** Release
`ffmpegkit-9.0.2-vt1` of this repo holds the tag's 22 xcframeworks stripped to visionOS +
tvOS slices plus `FFmpegKit-sources.zip` (the C shim target), produced by
`.github/workflows/ffmpegkit-repack.yml` + `tools/repack_release.py` (sparse clone of the tag:
its binaries are committed in git, there are no upstream release assets). `Package.swift`,
`checksums.json`, `RELEASE_TAG` are the workflow's artifact; `tools/fetch_binaries.sh` unpacks
everything, so `Sources/FFmpegKit` is no longer in git either. The 6.1.4 backports below are
upstream in 9.0.2 and `ffmpegkit-backports.yml` is retired once the branch merges. KSPlayer
port: `avcodec_close` removed, closed captions detected from `AV_FRAME_DATA_A53_CC` side data
(`AVCodecContext.properties` is gone), `NetworkDirectory.swift` deleted (SMB bridge).

The paragraphs below describe the 6.1.4 setup still on `main` until the branch merges.
FFmpegKit 6.1.4 is stock FFmpeg n6.1. Four upstream libavformat fixes are backported
(`Vendor/FFmpegKit-patches`): duplicate mastering-display boxes (YouTube HDR), duplicate
`ftyp`, fragment/index reset when HLS seeks back to pos 0 (trac #7359), HLS init-section read
pointer. Seeking in VP9 fMP4 HLS needs both the `ftyp` and reset fixes. Verified on desktop
FFmpeg n6.1 (stock vs patched, same streams: VP9 seek at 0.5/30/250/310 s, 4K HDR open,
H.264 HLS unchanged).
`.github/workflows/ffmpegkit-backports.yml` rebuilds FFmpeg with FFmpegKit's own plugin (same
configure line), splices only `mov.o` + `hls.o` into the released Libavformat (visionOS arm64,
tvOS arm64; tvOS arm64e kept original since apps don't link it), strips every xcframework to
the visionOS/tvOS slices (device patched, simulator stock), zips them and publishes release
`ffmpegkit-6.1.4-bp2` once (an existing tag is never overwritten; bp1 was device-only).
`Package.swift` is generated by `tools/package_xcframeworks.py` with path-based binary targets;
`tools/fetch_binaries.sh` downloads the zips with `gh` and verifies `checksums.json` (SwiftPM's
own binary download failed in CI). Commit Package.swift + checksums.json + RELEASE_TAG from the
workflow artifact.

Dolby Vision P5 needs `KSOptions.asynchronousDecompression = false` (FFmpeg hwaccel path) so
the RPU side data reaches the frame. P7/P8 bypass the mapping (HDR10/HLG base layer).

### SMB bridge (BassPlayer/NAS/SMBBridge.swift, 2026-11-08)
SMB no longer goes through FFmpeg. `AMSMB2` (libsmb2, LGPL-2.1, SwiftPM) lists shares and
directories and reads files; a loopback HTTP/1.1 server (Network.framework, 127.0.0.1, random
port) exposes each file as `http://127.0.0.1:<port>/smb/<share id>/<path>` with byte-range
support, so FFmpeg *and* AVPlayer can open NAS files (MV-HEVC from a NAS can go to AVPlayer).
One libsmb2 context per in-flight request (small per-share pool), one chunk in flight for
back-pressure, `Connection: close` per request (FFmpeg reconnects on seek, AVPlayer makes
parallel ranged requests). This removes the only reason to keep libsmbclient in FFmpeg, which
is the prerequisite for FFmpegKit 9 (below). KSPlayer's `NetworkDirectory` patch is now unused.
**Gotcha found the hard way:** the remote AMSMB2 package is a *dynamic* SwiftPM product and
the xcodegen-generated project did not embed it (no `Frameworks/AMSMB2.framework` in the IPA
while the binary loads `@rpath/AMSMB2.framework/AMSMB2`), i.e. a dyld crash at launch. It is
vendored under `Vendor/AMSMB2` with `type: .dynamic` removed in both manifests, and build.yml
now fails when any `@rpath/*.framework` the binary references is missing from `Frameworks/`.
FFmpegKit's own xcframeworks are dynamic too (they are embedded fine, hence the ~20 MB IPA).

### FFmpegKit 9.0.2 (plan, started 2026-11-08)
Facts checked: kingslay/FFmpegKit's latest tag is 9.0.2 = FFmpeg 9.0.2 (lavu 61.1, lavf 63);
all four of our n6.1 backports are upstream in it (mov.c duplicate mastering/ftyp, seek reset
at pos 0, hls init-section offset). The xcframeworks are committed in the repo at the tag
(no release assets; xros slices 216 MB, tvos 297 MB). libsmbclient and gnutls are gone;
libssl/libcrypto, libopus, libdovi, libplacebo and a `renderer.c` are new in `Sources/FFmpegKit`.
Upstream KSPlayer moved to 9.0.2 on 2026-10-07 but its FFmpeg-facing code is now a binary
`KSPlayer.xcframework`, so the API port of our vendored (2026-10-05, source) copy is ours to
do: known removals are two `avcodec_close` calls; the rest will surface as compile errors.
Steps: (1) SMB bridge — done; (2) workflow `ffmpegkit-repack.yml`: sparse-clone the tag,
strip to visionOS/tvOS, zip, checksums, generated Package.swift + the tag's `Sources/FFmpegKit`
shims, publish release `ffmpegkit-9.0.2-vt1`; (3) point `Vendor/FFmpegKit` at it, port
KSPlayer, drop `NetworkDirectory.swift`; (4) later: MV-HEVC through FFmpeg instead of AVPlayer.

### FFmpeg 9.1 (compiled in CI, 2026-11-21, branch `ffmpeg-9.1`)
FFmpeg `n9.1` was tagged on 2026-11-20. kingslay/FFmpegKit has no 9.1 tag and no longer
publishes its build plugin (9.x tags hold binaries and the patch files only; the last plugin
source is tag 6.1.4, for n6.1), so there was nothing to repackage. The owner chose to compile
it here, keeping FFmpegKit's configuration and its 13 patches.

**What the release is.** `ffmpegkit-9.1-vt1` has the same 22 xcframeworks + sources zip as
`ffmpegkit-9.0.2-vt1`. The seven FFmpeg ones (`Libavutil`, `Libswresample`, `Libswscale`,
`Libavcodec`, `Libavformat`, `Libavfilter`, `Libavdevice`) are built by
`.github/workflows/ffmpegkit-build.yml`; the other 15 (dav1d, OpenSSL, libplacebo, libass,
MoltenVK, ...) and `FFmpegKit-sources.zip` are copied byte for byte from the 9.0.2 release
(same checksums). No dependency was rebuilt: every version check in `configure` for the
enabled libraries is the same in n9.0.2 and n9.1.

**How it is built** (everything under `Vendor/FFmpegKit/ffmpeg-build/`):
- Source: `FFmpeg/FFmpeg` at tag `n9.1`, commit pinned in the workflow (`FFMPEG_COMMIT`).
- Patches: `patches/*.patch`, applied by `apply_patches.sh` with `git apply` (no fuzz); the
  build stops at the first one that does not apply. Ten are byte-identical to FFmpegKit
  9.0.2's and three were re-made for n9.1 (`05-h264_seek`, `10-http-redirect-cache`,
  `14-dashdec-seek`; what changed in each is in `patches/README.md`). `check_patch_origin.sh`
  compares the folder with FFmpegKit's tag in CI and fails if any other file differs.
- Configure line: `configure-args.txt`, recovered from the string embedded in the 9.0.2
  binaries (`--enable-shared`, `--enable-version3`, no `--enable-gpl`; `--arch` and
  `--enable-debug` vary per slice as upstream's do).
- Dependencies: the 9.0.2 xcframeworks (`base-release.json` names the release and its
  checksums), found through pkg-config files that `build_slice.sh` writes. dav1d, OpenSSL,
  libass, freetype, harfbuzz, fontconfig, srt, opus, lcms2 are static archives linked into the
  FFmpeg libraries; libzvbi, libplacebo, libfribidi stay separate dynamic frameworks.
- Vulkan headers: KhronosGroup/Vulkan-Headers at the revision MoltenVK v1.4.0 pins (header
  version 323), because FFmpegKit points pkg-config `vulkan` at its MoltenVK's include
  directory. The copy in FFmpegKit's `Sources/FFmpegKit/private` is 1.3.280 and is *not* what
  the binaries were built with: with it configure leaves `vulkan_1_4` off and the Vulkan VP9
  hwaccel and six Vulkan extensions present in the 9.0.2 libraries go missing (run
  44839237503 was built that way and its report showed it). No SPIR-V compiler is on the PATH, as upstream: the
  `*_vulkan` filters on the configure line stay disabled in both builds.
- Five jobs on `macos-15` (Xcode 26.3, SDK 26.2; the 9.0.2 binaries used SDK 26.5): xrOS
  arm64, xrOS simulator arm64, tvOS arm64, tvOS simulator arm64 and x86_64, about 4–6 minutes
  each in parallel. The dylibs get install name `@rpath/LibX.framework/LibX`, are stripped
  like upstream's and ad-hoc signed; device slices keep a dSYM.
- Package job (about 4 minutes): `assemble_frameworks.py` puts the binaries and headers into
  copies of the 9.0.2 frameworks (Info.plist, module map), lipo's the tvOS simulator pair,
  zips, writes `checksums.json`, `MANIFEST.txt` and `Package.swift`; `link_test.sh` then
  compiles and links an Objective-C file against all seven modules + the shim headers for
  every slice. A whole run takes about 10 minutes.

**What the package job asserts (any miss fails the run, nothing is published):**
- the configure line embedded in each new library (what `avutil_configuration()` returns)
  equals the one in the 9.0.2 library of the same slice and architecture, apart from `--prefix`;
- `FFmpeg version n9.1` is in every library whose 9.0.2 counterpart has `FFmpeg version
  n9.0.2` (all but libswscale, which has no such string in either), `n9.0.2` is in none, the
  Mach-O version and the headers match `expected-versions.json` (lavu 61.19.100, lavc
  63.24.100, lavf 63.16.100, lavfi 12.8.100, lavd 63.5.100, sws 10.5.100, swr 7.6.100) and
  `Lavc63.24.100` / `Lavf63.16.100` are present; major versions equal the base's;
- platform, minimum OS and the set of `@rpath` libraries each library loads equal the base's
  (a missing or extra embedded framework would be a dyld crash at launch);
- no header of the base is gone except `libavutil/libm.h` (removed in 9.1);
- no decoder, demuxer, muxer, protocol, filter, bitstream filter or hwaccel that the base
  library has is missing (string based, since the base has no `config_components.h`; names
  shorter than six characters are reported, not judged).
`MANIFEST.txt` (in the artifact and in the release notes) lists the rest: sizes, exported
symbols, components new in 9.1, system load commands.

**Known differences from the 9.0.2 binaries that remain:**
- tvOS `Libavfilter` is about 0.45 MB smaller: upstream's link pulled part of the static
  libdovi (Rust runtime objects) into it; FFmpeg calls nothing in it (libplacebo carries its
  own copy), and ours links without it. visionOS upstream does not have it either.
- `Libavdevice` additionally loads the system `libobjc`.
- A few `av*` symbols that 9.0.2 libraries re-exported from another FFmpeg library are now
  only in the library that defines them (the library no longer imports them); none is gone.
- Built with SDK 26.2 instead of 26.5.

**To repeat the build** push any change under `Vendor/FFmpegKit/ffmpeg-build/` or to the
workflow file (it runs on push; `workflow_dispatch` only works once the workflow is on
`main`). Every run builds and checks; a run publishes only when `PUBLISH` is `"true"` *and*
release `RELEASE_TAG` does not exist. The release is created as a draft and made public after
all 24 assets are up, so a failed upload leaves nothing behind. **Never overwrite a release:**
to publish again bump the suffix (`-vt2`).

**To bump FFmpeg** (or rebuild with a change): in `ffmpegkit-build.yml` set `FFMPEG_TAG`,
`FFMPEG_COMMIT`, `RELEASE_TAG` and `PUBLISH: "false"`; put the new library versions in
`expected-versions.json`; push and read the dry run. A patch that no longer applies: see
`patches/README.md` (re-context only, record it, add it to `REMADE` in
`check_patch_origin.sh`). A component reported as "in base only" means configure detected
something differently: fix the cause (it was the Vulkan headers last time), do not relax the
check. When the dry run is green set `PUBLISH: "true"`, push, download artifact
`ffmpegkit-package` of that run and commit its `Package.swift`, `checksums.json` and
`RELEASE_TAG` into `Vendor/FFmpegKit` (the artifact has `DRY-RUN.txt` instead of `RELEASE_TAG`
when its checksums belong to no release), then `PUBLISH` back to `"false"`. If FFmpegKit
publishes a matching tag later, `ffmpegkit-repack.yml` is the simpler route and its release
can become the new base (`base-release.json`); a new base needs its configure line re-read
(`configure-args.txt`) and the MoltenVK revision re-checked (`VULKAN_HEADERS_COMMIT`).

**What changed for the app, n9.0.2 → n9.1 (checked 2026-11-21):**
- **No source change was needed.** `Vendor/KSPlayer` and the app compile unchanged for both
  platforms: no public function was removed between the two header sets, the library major
  versions are the same, and the shim sources are the 9.0.2 ones.
- `AVFormatContext.io_open` (the `KSOptions.reconnectNestedHTTP` wrapper in
  `MEPlayer/MEPlayerItem.swift`): same declaration in both versions; compiles as before.
- `avcodec_parameters_to_context()` no longer copies `AVCodecParameters.initial_padding` into
  `AVCodecContext.delay` (lavc 63.23.101). Nothing in KSPlayer or the app reads
  `AVCodecContext.delay`, `initial_padding` or `seek_preroll`; contexts are made in
  `MEPlayer/AVFFmpegExtension.swift` (`createContext`) and only handed to the decoder.
- MVC (`MEPlayer/Edge264Decode.swift`): it reads `AVCodecParameters` (codec id, profile, avcC
  extradata) and raw `AVPacket` data and never touches an `AVCodecContext`, so the `delay`
  change cannot reach it. Between the tags the H.264 parser only gained data partitioning
  (NAL type 2) and a field-order default, and the Matroska demuxer changes do not concern MVC.
  **Not tested:** there is no MVC sample in CI.
- HTTP keep-alive: `multiple_requests` now defaults to -1 ("auto") instead of 0. Reading
  `http.c`: auto asks for keep-alive only on a request with a bounded range, which is sent
  only when `request_size` / `initial_request_size` are set (default 0; the app sets
  neither), so the requests the app makes still say `Connection: close`. YouTube sessions
  set `http_persistent=0` as before, and a `Connection: close` reply (what the SMB bridge
  sends) is still honoured.

**What CI showed, and what it did not:**
- `build.yml` run 44845396279 (`59badf9`): visionOS and tvOS green; the packaging step shows
  the embedded frameworks, and the embedded libraries carry `FFmpeg version n9.1`. visionOS
  IPA 23,975,930 bytes (9.0.2 build `c7e0418`: 23,601,871).
- `e2e-tests.yml` on the visionOS simulator, 9.1 (run 44845398776, `59badf9`) and, for
  comparison, 9.0.2 (run 44842283289, `c7e0418`): **both runs fail, and not because of
  FFmpeg.** On the `xcode-27` runner the simulator is so slow that XCUITest's UI queries time
  out ("Failed to get matching snapshots: Timed out while evaluating UI query"); the 9.0.2 run
  lost all four tests that way before any playback, the 9.1 run passed `testTabsRender` (in
  22 minutes) and lost the other three. The suite last passed on 2026-11-08 and needs repair
  before it can gate anything (see §7).
- The 9.1 run's NAS test did get as far as playing: it listed the share, tapped `sample.mp4`,
  and the screen recording in the artifact shows the player window about 70 s later with the
  test clip's colour bars, the timecode advancing (frame 1 → 4 in the last two seconds of the
  recording) and the chip reading `Bass tap · 48 kHz · 2 ch · -21 dB · FFmpeg`. So with 9.1
  the SMB loopback bridge → `http.c` → demux → video and audio decode → bass tap chain works
  in the simulator. The test still failed: the chip query timed out before the window appeared.
- **Not shown by anything:** YouTube (the test never got past launch), Plex, seeking, long
  playback, HDR / Dolby Vision, MVC, VideoToolbox on hardware, tvOS at run time, and
  everything on the headset. No 9.1 build has been installed on a device.

## 4. Known risks — check these first on hardware

Ordered by likelihood of needing a fix.

1. **Dolby Vision P5 colours wrong** — sign of offsets, limited-vs-full range, matrix
   orientation in `doviToPQ`. Compare with the Apple TV app on the same film. Reference:
   libplacebo `src/shaders/colorspace.c` (`pl_shader_dovi_reshape`, DOLBYVISION branch).
2. **Cinema screen (rewritten 2026-11-08, untested on hardware).** Design target (owner's
   words + screenshots of Plexi/Skybox/Moon): a black void, a very large screen (~85° of view by
   default), subtitles along the picture's bottom edge, a floating glass control panel under the
   screen that appears on tap and fades while playing, and **no app window**. Playback therefore
   lives in `LibraryStore.playback` (`PlaybackController`: KSPlayer coordinator + FFmpegSession);
   the cinema dismisses the player window on appear (`detachedForImmersive`, and KSPlayer's
   `Coordinator.keepsPlayerWhenViewGoesAway` patch keeps the player alive without its view) and
   reopens it on exit. Stop ends playback and closes everything (from the cinema: closes the
   space first, the reopened window finishes the stop — `stopAfterCinema`). Second device pass
   (same day): log uploads arrived empty (file-handle logger rewritten to an in-memory ring),
   the screen showed as a grey sliver (no frames reaching the renderer? aspect now clamped and
   logged; a live debug line sits on the panel), the panel was under the far-away screen (now
   anchored 1.35 m in front of the viewer), tapping the panel hid it (tap toggles only on the
   screen/backdrop now), default curve is 0 with a Curve slider on the panel. First on-device attempt
   showed the black dome with a magenta box (RealityKit's failed-material colour) and the
   settings popover did nothing. Now: native `AVSampleBufferVideoRenderer` + `VideoMaterial`
   path (§2 data flow 6), the player window becomes a remote (controls + screen settings
   inline, picture hidden) while the screen is open, Stop button closes everything. Third
   device pass (2026-11-08 evening): **the native cinema path works** — the user's screenshots
   show the film on the big screen with subtitles and the audio menu; the earlier grey band was
   a one-off. Remaining complaints that pass: subtitles too large (now a shared "Subtitle size"
   setting, `SubtitleSize.key`, Aa menu in the transport bar + picker in the screen sheet;
   cues are drawn as plain strings because the parsed cue's own font attributes overrode the
   SwiftUI font), audio labels too long for visionOS menu rows (`TrackLabel.cleanTitle` strips
   the language and abbreviates codecs), closing the player window with its close button left
   audio running (SwiftUI `onDisappear` is not delivered for a window closed that way — the
   controller now watches `UIScene.didDisconnectNotification` for the player window's scene,
   found via `WindowSceneProbe`, and pauses on `didEnterBackground`), the cinema's Stop/Exit
   now open the library/player window *before* dismissing the space instead of relying on the
   space's onDisappear (`stopAfterCinema` is gone). Log uploads arrived as 1 byte because the
   Diagnostics row held three plain Buttons in one HStack inside a Form: in a List row they all
   fire on one tap, so "Send" also ran "Clear" first. Each control is now its own row, and a
   "Stream log live to computer" toggle posts new lines every 2 s (`DiagLog.setLive`,
   receiver appends to `logs/live-<device>.log`). Picture controls
   (brightness/contrast/saturation) were dropped with the CoreImage path. Fourth pass (same
   evening, first one with the live log stream): (a) a visionOS window closed with its close
   button keeps its SwiftUI view tree alive and *updating* — KSPlayer's `updateUIView` then
   re-created the player 80 ms after `end()` (so Stop/close "didn't work"), and the ghost's
   autoplay opened a second item when a film ended. `KSVideoPlayer.updateView` no longer
   resurrects a nil player layer under `keepsPlayerWhenViewGoesAway`, and `PlayerScreen` goes
   inert once its `UIWindowScene` disconnects. (b) The space's onDisappear was not delivered
   on one exit, leaving `isOpen`/`detachedForImmersive` stuck ("Playing on the cinema screen"
   over a window). Closure bookkeeping is now `ImmersiveScreenModel.noteClosed` (idempotent),
   run after every `dismissImmersiveSpace()` we issue, from onDisappear, and from
   `reconcile()` when a window appears/activates and the space's frame tick is stale. (c) The
   library window is dismissed while the cinema is up and reopened on exit. (d) In the cinema
   `PlaybackController` creates the player itself (`coordinator.makeView`) and runs autoplay
   (`autoplayNextInCinema`) since no window exists. (e) YouTube dubbed videos: the HLS master
   picker preferred DEFAULT=YES, which YouTube sets on a dub (Japanese); now original →
   device language → DEFAULT → first, and every rendition is kept (preferred first) so the
   audio menu can switch; KSPlayer discards unselected streams so only one is downloaded.
   Fifth pass: the screen ignored where the user was looking (recentre fired 300 ms after
   tracking started, before a device anchor existed, and only used yaw). Placement is now the
   gaze line: `recentre` sets yaw *and* tilt (pitch) from the head pose, `height` is an offset
   from that line, `ImmersiveScreenModel.position` puts the screen `distance` along it, the
   HUD follows the same line, dragging moves the screen on a sphere around the viewer; the
   initial recentre retries until the anchor is tracked. Height/Tilt sliders are on the cinema
   panel (second row). `openWindow(id:)` on the value-less library WindowGroup opens a new
   instance each call — three callers left three library windows — so `MainWindowTracker`
   opens one only when no library scene is connected.
   Sixth pass — **judder on every film**: the live log showed `[video] video delay=-0.2 …
   drop next frame` every 80–400 ms with 9–16 decoded frames queued, in the window and in
   the cinema alike. Cause: `KSOptions.preferredFrame` paces `MetalPlayView`'s CADisplayLink
   at the content rate (24 ± range 24–48); the 90 Hz panel cannot do that and settles on a
   divisor (22.5/18 Hz), so rendering runs slower than the film and the clock sync drops
   frames in bursts. Now `preferredFrame = false` (made public) and on visionOS the link asks
   for 60–120 Hz, preferred 4× the film rate (96 for 24p, if the panel grants it). Residual
   3:4 cadence judder at 90 Hz is inherent unless the system grants 96 Hz. Also seen: ~30
   `spatialPlaybackCapabilitiesChanged` notifications in 200 ms when the immersive space
   opens; KSMEPlayer reconfigures audio on each (one-off hiccup at cinema open, not fixed).
2b. **Subtitles / audio tracks (2026-11-08).** KSPlayer's stock view hid its subtitle menu in a
   scene ornament that collided with the app's; visionOS now uses the app's own chrome
   (`Player/PlayerChrome.swift`: transport, scrubber, audio/subtitle/speed menus, 3D +
   projection pickers, cinema toggle, Stop; controls and the bass-tap chip fade after 4 s).
   Subtitles render via `SubtitleOverlay` from KSPlayer's `SubtitleModel.parts`. tvOS still
   uses `KSVideoPlayerView`.
3. ~~Player crashes on play~~ — FIXED 2026-11-08: `autoDeInterlace` put the software `idet`
   filter into the VideoToolbox pipeline; the graph failed to configure and KSPlayer then
   pushed frames into it. Now off in `FFmpegConfig.makeOptions`, and `Filter.swift` tolerates
   configuration failures. Repro: E2E test `testPlexLibraryAndPlay` (crash log in the artifact).
2. **Bass tap never installs.** `FFmpegSession.poll()` needs
   `engine.mainMixerNode.outputFormat(forBus:0).sampleRate > 0`. If the chip stays "Bass tap
   off", log the format and `layer.state`; check `KSOptions.audioPlayerType` took effect
   (tvOS may prefer `AudioRendererPlayer`).
3. ~~**Lead delay rewiring**~~ **crashed the app** the first time the owner set a Bass lead
   (2026-11-21, YouTube, build `3013b19`): `BassEngineTap.applyLead` re-plumbed mixer → delay →
   output on the running engine. Fixed on branch `fix/bass-lead-crash`: KSPlayer's
   `AudioEnginePlayer` owns an `AVAudioUnitDelay` wired between the main mixer and the output in
   `prepare(audioFormat:)`, while the engine is stopped and reset, for mono/stereo mixes only;
   afterwards only `leadDelay` (delay time; dry-only at 0) changes. The tap stays on the mixer,
   ahead of the delay. `options.videoDelay` now follows `tap.effectiveLeadSeconds`, so a format
   without the delay node (more than two channels) delays neither sound nor picture. The exact
   exception was not captured; `CrashCapture` (App/) now writes uncaught exceptions and fatal
   signals to `Caches/lastcrash.txt`, and the next launch logs it under category `crash`.
4. **Stereo material fails to load** (`StereoScreen.usda`, hand-written MaterialX with
   `ND_realitykit_cameraindexswitch_color3`). Log says "stereo material unavailable";
   fallback is left-eye-only. Fix: rebuild the same graph in Reality Composer Pro on any Mac
   and drop in its exported `.usda`.
5. **Immersive orientation / colour.** Vertical flip is a toggle. VR sphere may be mirrored
   left-right (negate `x` in `ScreenMesh.makeVR`). HDR path uses rgba16Float + extended
   linear Display P3; if washed out, match the buffer's transfer function or use the 8-bit toggle.
6. **Inverted 3D depth** on some rips (right-eye-first): add a left/right swap toggle (swap
   the two eye rects in `StereoFormat`).
7. **YouTube stops playing** — client identities out of date. Update `Client.playbackOrder`
   in `InnerTubeClient.swift` from yt-dlp `youtube/_base.py` (INNERTUBE_CLIENTS) and
   `_video.py` (`_DEFAULT_JSLESS_CLIENTS`). State checked 2026-11-08 from the owner's home IP:
   VISIONOS + visitor id → HLS to 2160p60 incl. HDR, every segment fetchable without a PO
   token; IOS has HLS only for some videos (otherwise adaptive URLs 403 after ~1 MB);
   ANDROID_VR bot-checked, TV embedded retired, WEB unplayable. Without a visitor id
   VISIONOS gets "Sign in to confirm you're not a bot". "Made for kids" videos don't play on
   VISIONOS (falls back to IOS).
   HDR variants (VP9 profile 2, PQ) are picked when "HDR when available" is on: first thing to
   check on hardware is whether 4K60 10-bit VP9 decodes in real time (VideoToolbox VP9 on M2 /
   A15 is unconfirmed; FFmpeg falls back to software). Seek/resume rely on the FFmpegKit
   backports (§3). Verified on desktop FFmpeg n6.1 with the same streams; not yet on hardware.
8. **SMB against SMB3-only NAS** — libsmbclient should negotiate; options go through
   `NetworkDirectory.list(options:)`. Guest access with empty username on Windows untested.
8b. **Jellyfin library size** — same treatment as Plex (series cards + `Shows/{id}/Episodes`,
   movies paged 500 at a time, decode off the main thread). Untested against a real server
   since the change.
8c. **YouTube account (2026-11-08, untested).** Google sign-in in a `WKWebView`
   (`YouTube/YouTubeAccount.swift`); youtube.com cookies stay in WebKit's store; feeds use the
   WEB client with `SAPISIDHASH` + cookies (`InnerTubeClient.browse`), parsed by a generic
   walker that knows the old renderers and the 2024+ `lockupViewModel`. Feeds: Home
   (`FEwhat_to_watch`), Subscriptions, History, Watch later (`VLWL`), Liked (`VLLL`), Playlists
   (`FElibrary`) → `VL<id>`. Playback stays anonymous (visitor id). Risks: Google refusing the
   embedded browser ("this browser may not be secure") — then try a desktop Safari user agent on
   the WKWebView; `FElibrary` layout changing — check `DiagLog` "browse … → N videos".
9. **Plex library size.** Series are listed as one card each and open a season/episode page
   (`ShowEpisodesView`, episodes from `/library/metadata/<id>/allLeaves`, cached for
   autoplay-next); movies load in pages of 500 (`X-Plex-Container-Start/Size`, title-sorted,
   cast/genre elements excluded) and appear as each page lands; JSON is decoded off the main
   thread. Before 2026-11-08 the app fetched every episode of every show in one go — 134 MB of
   JSON on the owner's server — and the spinner never ended (seen on the headset and in CI).
10. **Plex connection choice**: `connect(to:)` probes every advertised address (plus an
   `http://IP:port` twin for each LAN `plex.direct` one) with `/identity` and takes the first
   that answers, LAN first, relay last; a stale saved address triggers one rediscovery. The
   owner's OpenWrt router has `plex.direct` in dnsmasq's `rebind_domain`; other users with
   rebind protection fall back to the http twin automatically.
11. **Firmware drift control** nudges one sample per second when off by >15; scale with error
    if the buffer still drifts. **A1S line-out level** may clip some subs: lower registers
    0x2E–0x31 in `codecInit()` (0x1E ≈ 0 dB, ~1.5 dB per step). **AC101 variant** unsupported.
    **BLE memory (fixed 2026-11-20):** `platform = espressif32` was unpinned and had moved to
    8.0.0 (Arduino core 3.3.x, ESP-IDF 5.5); it is now pinned there, with NimBLE-Arduino at 1.4.3. That core's `initArduino()` frees the Bluetooth
    controller memory unless a BLE library registers through `esp32-hal-alloc-ble-mem.h`;
    NimBLE-Arduino 1.4.3 does not, so `esp_bt_controller_init()` returned
    `ESP_ERR_INVALID_STATE` and the board reboot-looped. `main.cpp` now includes that header
    itself. Keep the include if NimBLE or the platform is bumped, until NimBLE registers on
    its own. A CI build cannot catch this; it only fails at boot.
12. ~~Free-ID signing prompts~~ — Local Network permission was present after the first
    install (2026-11-08). Bluetooth prompt still to be seen once the receiver exists.
13. **New UI untested on hardware** (built 2026-11-08, checked only in the simulator via
    `ui-screenshots.yml`): TabView `.sidebarAdaptable`, player in a separate window on
    visionOS (`WindowGroup(id: "player", for: MediaItem.self)`), `fullScreenCover` on tvOS.
    tvOS focus behaviour in the grids and the YouTube text field needs a look on the Apple TV.
14. **Timestamped frame pacing has never run on a device** (§0). CI compiled it for both
    platforms and the visionOS simulator played a 720p60 H.264 file with it (E2E run
    44873700431, numbers from the app's own log in the `e2e-results` artifact: 600 frames
    enqueued per 10 s at 60.0/s, lookahead up to 150 ms, clock error mean −0.2 ms with no
    trims and no resyncs, renderer `rendering`, the system's count 4–32 dropped of 600. While
    XCUITest held the app's main thread for 26 s the pump still enqueued 1834 frames in
    30.6 s and the system counted 46 dropped; the display-link loop under a 28 s block of
    the same kind showed 18 frames in 29.5 s. With the stall test on, the display-link loop
    in the simulator lost 43–79 frames per 10 s.) That is a simulator on a runner without a
    GPU: it shows the mode starts, plays and does not need the main thread to keep feeding
    the renderer. It says nothing about smoothness or sync on the headset.
    Unknown until the headset says so, in the order I would check them:
    (a) whether queued frames survive a blocked main thread on visionOS at all (the stall
    test; no Apple text promises it);
    (b) A/V sync and Bass lead: the anchor uses the same audio readings as the old clock but
    stamped on the audio thread instead of on arrival at the main thread, so the picture
    should sit a few ms earlier than before, not more;
    (c) whether rate trims of up to 3 % on a control timebase are followed smoothly by the
    layer (Apple documents rate and time control, not small trims); watch `trims` and
    `resyncs`: steady single-digit trims are the design working, resyncs outside starts and
    seeks are not;
    (d) how the renderer treats a frame that is already due when enqueued (the pump keeps one
    every 0.25 s when the decoder is behind; if the system discards those the picture
    freezes while `enqueued` still counts, and the YouTube watchdog, which counts frames
    handed over, would not notice);
    (e) HDR10/HLG through the timestamped path (same layer and buffers as before, so
    expected unchanged) and the one-eye 3D crop (the aspect is applied on the pump's queue,
    up to 150 ms before the crop rectangle changes);
    (f) the last 150 ms of a file may not be shown: the player finishes when the audio does.
    The renderer calls used (`enqueue`, `isReadyForMoreMediaData`, `flush`, `status`) are
    deprecated from OS 27.0 in favour of `AVSampleBufferVideoRenderer.Receiver`, which only
    exists from 27.0 and only through an `AVSampleBufferRenderSynchronizer`; with deployment
    targets 26.0 / 18.0 the old calls are the ones to use and compile without warnings
    (checked against the Xcode 27 SDK headers in CI). Move to the receiver when the targets
    reach 27.

## 5. Not done, and why

- **Blu-ray 3D (frame-packed MVC) — DONE 2026-11-08, untested on device.** `Vendor/edge264-mvc`
  (BSD-3, commit 515a7ba, one C translation unit, its own local SwiftPM package with the
  Makefile's iOS flags) + `Vendor/KSPlayer/.../MEPlayer/Edge264Decode.swift`, a
  `DecodeProtocol` picked in `makeDecode(assetTrack:firstPacket:)` when the H.264 track is
  profile 118/128 or the first packet carries NAL 14/15/20 (`KSOptions.mvcSoftwareDecode`).
  NALs are fed one by one (avcC length-prefixed or Annex B; SPS/PPS from avcC first and after
  every flush); each decoded pair is packed into ONE full side-by-side NV12 CVPixelBuffer
  (base | dependent) so the existing packed-3D path does the rest: the track sets
  `decodesStereoSideBySide`, `FFmpegSession.poll` sees it and re-applies stereo as `.sbsFull`
  (window crops to the left eye, cinema gets `viewPackingKind = sideBySide`), the chip says
  "3D MVC". Falls back to FFmpeg (2D base view) if the decoder fails, like VideoToolbox.
  Not handled: m2ts/ssif with the dependent view on a separate PID (needs stream merging),
  10-bit MVC (does not exist on Blu-ray). Perf unknown on M2: 1080p ×2 software decode at 24p
  should fit (edge264 is faster than FFmpeg's h264 per the project's benchmarks), watch the
  `video delay` lines in the log. Offline alternative remains BD3D2MK3D/FRIM → half-SBS MKV.
- **App icon (2026-11-08):** `tools/make_icons.py` (Pillow) generates the visionOS layered
  icon (`BassPlayer/Assets.xcassets/AppIcon.solidimagestack`) and the tvOS layered icon + top
  shelf images (`Assets-tvOS.xcassets`); each target excludes the other's catalog in
  project.yml. Re-run the script to change the artwork; `docs/icon-preview.png` is the flat look.
- **DRM services (Netflix etc.).** Not possible and not to be attempted: streams are
  encrypted and keys only reach Apple's own pipeline; impersonating the client would mean DRM
  circumvention. Owner asked theoretically and accepted the answer.
- **System-wide audio capture** — visionOS has no third-party audio driver layer.
- **DLNA/UPnP, cloud drives, 3D theatre environments, 2D-window picture controls**
  (hardware frames would need `hwdownload`), **Plex transcoding for the AVPlayer fallback**.
- **Paid-account features** (TestFlight, App Store).

## 6. How to work on it

- Branch → `gh workflow run build.yml --ref <branch>` → poll every 30 s → fix → merge
  `--no-ff` into `main`. Firmware changes trigger `firmware.yml` on `main`; for a branch, use
  `gh workflow run firmware.yml --ref <branch>`.
- **Public releases (2026-11-21).** Visitors are sent to the latest release, not to Actions
  artifacts (those need a sign-in and expire after 90 days). `git tag vX.Y.Z && git push origin
  vX.Y.Z` on a green `main` makes the release: `build.yml` attaches both IPAs, `firmware.yml`
  the six `.bin` files (path filters do not apply to tag pushes, which is why the three
  `ffmpegkit-*` workflows are limited to branch pushes). Then attach the two
  calibration videos (`tools/make_bass_sync_videos.py`) and write the notes with
  `gh release edit`. The Vision Pro installer is the iloader fork's release
  (`muzam2/iloader`, tag `vp-2.4.1-1`, built on the workstation with
  `npx tauri build --bundles deb` and the updater artifacts switched off); its SideStore
  button installs `muzam2/SideStore` `visionos-0.7.3-autorenew`, and it no longer checks
  upstream for updates. Forks build because `fetch_binaries.sh` always downloads from
  `muzam2/vision-bass-player`. The repo is GPL-3.0 (`LICENSE`).
- Failed job errors: `gh run view <id> --log-failed | grep "error:"`. The build step greps the
  xcodebuild output so the Actions UI shows only `error:` and `BUILD` lines; the full log is
  uploaded as an artifact on failure.
- The vendored KSPlayer is the place to read APIs before guessing; useful files:
  `AVPlayer/KSOptions.swift`, `MEPlayer/AudioEnginePlayer.swift`, `MEPlayer/KSMEPlayer.swift`,
  `AVPlayer/KSVideoPlayer.swift`, `SwiftUI/KSVideoPlayerView.swift`, `MEPlayer/MetalPlayView.swift`.
- Firmware can be built locally with PlatformIO if the registry is reachable; otherwise CI.
  On the owner's Windows PC: `python -m platformio run -e esp32-a1s -t upload --upload-port COM3`
  from `firmware/esp32-bass-receiver` (first build downloads the toolchain, about 8 minutes;
  later builds about 30 s). The boot log is at 115200 baud and should show
  `[codec] ES8388 init ok` then `[boot] BassSub advertising`.
- **Seeing the UI without a headset:** `gh workflow run ui-screenshots.yml --ref <branch>`
  (also runs on pushes to `ui-redesign`). It builds for the visionOS and tvOS simulators,
  launches with `BASSPLAYER_DEMO=1` + `BASSPLAYER_SCREEN=<tab>` and uploads one PNG per screen.
  `DemoData.swift` seeds the clients (`enableDemo` on Jellyfin/Plex/YouTube) and a few
  part-watched items. Download with `gh run download <id> -n screenshots-visionos`.
  `settings-diagnostics` is Settings scrolled to the Diagnostics switches
  (`BASSPLAYER_SETTINGS_SECTION=diagnostics`).
- **Playing in the simulator:** `gh workflow run e2e-tests.yml --ref <branch>` (all tests,
  30 min or more) or with `-f only="testNASPlayTimestamped testNASPlayTimestampedUnderStalls"`
  for a subset. The NAS tests play a generated 720p60 clip in either frame-pacing mode
  (`BASSPLAYER_PACING=timestamped|display-link`, `BASSPLAYER_STALL_TEST=1`; both honoured
  only together with `BASSPLAYER_UITEST=1`) and read the mode, the frame count and the last
  `render:` line from a test-only element (`PacingProbe`). `E2E …` lines in the job log and
  `bassplayer.log` in the `e2e-results` artifact carry the numbers. **Trust the log, not the
  verdicts:** on the current runner XCUITest's queries often fail with "Timed out while
  evaluating UI query" although the app is playing (all four tests failed that way on
  unchanged `main` code on 2026-11-21, run 44842283289); the app's main thread shows blocks
  of 20–28 s in the log at those moments.
- **Logs from the headset:** Settings → Diagnostics → "Send log to computer" posts the in-app
  log (`DiagLog`, app + KSPlayer messages) to `tools/diag_receiver.py` running on the LAN box
  (`python3 tools/diag_receiver.py --bind <ip> --port 8799 --dir <ipa dir>`; logs land in
  `<dir>/logs/`). "Stream log live to computer" (remembered across launches) appends new lines
  every 2 s to `<dir>/logs/live-<device>.log` — `tail -f` it while the user tests. "Show log"
  is a live tail inside Settings. The same server serves the `.ipa` for installing through
  SideStore in Safari.
- **Installing on the Vision Pro:** see §0 (Safari download from the diag receiver → SideStore
  "+"). Fallback: the ported iloader (`~/src/iloader-vp/src-tauri/target/release/iloader`,
  DISPLAY=:10), headset awake, Import IPA.

## 7. Suggested next steps, in order

**First: run the frame-pacing acceptance test on the headset** (§0, "Timestamped frame
pacing"). If it holds: make timestamped the default, then give the cinema screen the same treatment
(its `AVSampleBufferVideoRenderer` has no settable timebase, so it needs an
`AVSampleBufferRenderSynchronizer` steered with `setRate(_:time:atHostTime:)` from the same
audio readings, and the frame sink must then be fed from the pump), then bring Dolby Vision
profile 5 and 10-bit software frames onto the queue by rendering them offscreen into pixel
buffers (report item 4). Smaller follow-ups: try `CMAudioClockCreate` as the timebase's
source clock so the trim has less to do; move to the 27 receiver API when the deployment
targets allow. If it does not hold: report item 4's dedicated render thread.


0. **Verified on device 2026-11-10 (21 Bridges, 4K HEVC, DTS-HD MA 5.1):** the bass tap
   works — mixer tap delivers 48 kHz 6-channel planar buffers, the extractor takes the LFE
   channel (index 3), ~50 packets/s, levels follow the film; BLE stays "scanning" (no
   receiver yet). visionOS keeps 5.1 → spatial audio renders it, so LFE is not lost in a
   downmix. Found + fixed: the tap was installed before the graph ran, so the extractor was
   configured from the placeholder 44.1 kHz stereo format and decimated 9 % too fast (now
   waits for the running engine and re-reads every buffer's format). Judder fix confirmed:
   8 frame drops in a minute, all at cinema open / unpause / window reopen, none in steady
   state (was ~700/min). Cinema gaze-line placement, exit and library reopen all behaved.
0b. **YouTube seek/perf, measured 2026-11-10** ("Diablo 2 … 8K", 2160p60 VP9 → VideoToolbox
   refuses VP9 on the headset, software decode): three seeks resumed after 8.6 / 2.8 / 5.0 s —
   the seek itself takes <1 ms (inaccurate seek lands on the segment keyframe), the wait is
   fetching the segment plus KSPlayer's `preferredForwardBufferDuration` (was 4 s of 4K60
   software decode) → now 1.5 s. Steady state dropped ~2 frames/s at a constant −75 ms lag
   (decoder queue full, so the renderer/upload of 4K60 software frames is the limit) → the
   variant picker now keeps software-decoded variants within a pixel-rate budget
   (`HLSVariantPicker.softwareDecodePixelRateBudget`, 1440p60 / 2160p30 pass, 2160p60 does
   not); H.264 variants are unaffected. "keepalive request failed" after seeks is FFmpeg's
   HLS persistent-connection retry against googlevideo — now disabled (`http_persistent=0`).
   Second round (same day, 1440p60 VP9): seeks resumed in 1.0–3.1 s with zero drops and A/V
   together (`isSecondOpen` off). Remaining latency is FFmpeg's HLS seek reading the segment
   that contains the target and discarding up to the first keyframe ≥ target = the *next*
   segment start, so ~1.5 segments were fetched per seek. Now `FFmpegSession.learnSegments`
   reads the media playlist once and `KSOptions.seekSnap` (patch, applied in
   `KSMEPlayer.seek`) snaps every user seek down to a segment start (sponsor skips bypass it);
   buffer requirement 1.0 s. Expect ~1–1.5 s.
   Seen once: a TCP reset from googlevideo mid-segment → FFmpeg's `reconnect_streamed` restarted
   the segment at byte 0 → duplicated bytes → VP9 header errors → video frozen 12 s, audio on
   (self-recovered at the next keyframe). YouTube sessions then set `reconnect=1,
   reconnect_streamed=0, reconnect_on_network_error=1, reconnect_delay_max=2`. **That did
   nothing:** FFmpeg's HLS demuxer gives its segment connections only a fixed list of options
   (`ffio_copy_url_options` plus `seekable`), so `reconnect*` in `formatContextOptions` never
   reaches them. It happened again on 2026-11-20 (`IO error: Connection reset by peer` while
   buffering ahead; 34 s later ~450 VP9 header errors in 2 s, then no video frames at all with
   audio and the bass tap running on). Cause in `hls.c`: a segment read error is treated as the
   end of the segment, so the fMP4 parser gets a cut-off fragment followed by the next segment.
   Fix on branch `fix/youtube-stall-recovery`, two layers. (1) `KSOptions.reconnectNestedHTTP`:
   `MEPlayerItem` wraps the format context's `io_open` and adds `reconnect`,
   `reconnect_on_network_error`, `reconnect_delay_max=2` to every nested HTTP open, so `http.c`
   resumes with a Range request (needs Content-Length and range support; look for `Will
   reconnect at N` in the log). Also `seg_max_retry=2` for segments that fail to open.
   (2) `FFmpegSession.watchForVideoStall` (YouTube only): no frame at the renderer for 3 s
   while playing, on screen and the clock moved 2 s → seek to the current position, at most
   three times in two minutes; logs `video stalled at …`.
   **First real reset with that build, 2026-11-20 23:39:** layer 1 did nothing (no `Will
   reconnect at` / `Will retry at` line after `IO error: Connection reset by peer`; unknown
   whether the options are not reaching the connection or googlevideo's reply is treated as
   non-seekable), the picture stopped 38 s later with a single VP9 header error, the watchdog
   fired on time, and **three seeks did not bring one frame back** (state went buffering →
   playing each time). Branch `fix/stall-reopen`: the watchdog now calls
   `KSPlayerLayer.reopen()` (new, vendored patch: stop, `player.replace` with the same URL,
   prepare; `set(url:)` is a no-op for an unchanged URL) with `startPlayTime` at the segment
   start, i.e. a fresh demuxer and decoders in the same player. `MEPlayerItem` also logs the
   first two nested opens (`nested open N with reconnect options: <host>`) so the next log
   shows whether layer 1 is applied at all. Not yet seen working. The watchdog does not cover
   a reset on the audio connection, and whether the bass tap survives a reopen is unchecked.
   **Look to Scroll** (visionOS 26): `View.lookToScroll()` on RootView and PlayerScreen; the
   user must also enable it in the headset's Settings.
1. **On-device verification of the remaining changes** (built, not yet confirmed on the headset): FFmpeg 9.1 on branch `ffmpeg-9.1` (§3 "FFmpeg 9.1"; nothing of it has run on hardware: play one item per source, seek, check YouTube for "keepalive" / reconnect lines in the log), FFmpegKit 9.0.2 (Plex/Jellyfin film with subtitles, YouTube seek, Dolby Vision P5),
   the SMB bridge (NAS browse + play), MVC 3D Blu-ray (needs a MakeMKV 3D MKV on the server;
   watch `video delay` lines for decode speed), the new icon, the judder fix (display link at
   panel rate — "drop next frame" lines should be rare).
2. **MVC follow-ups if it works:** left/right swap toggle, SSIF/m2ts with the dependent view on
   its own PID (stream merge), a "3D MVC" badge on library cards (needs server metadata).
3. **Timing tune** once the ESP32 arrives: one-tap "measure latency", auto-set `bass.leadMs`.
4. **Cinema polish:** environments other than black (owner wants black for now), picture
   controls (brightness/contrast were dropped with the CoreImage path; libplacebo is now in the
   FFmpeg build and could do tone mapping), debounce the 30 `spatialCapabilityChange`
   notifications at cinema open.
5. **Library UX:** detail sheet before playing, poster caching for large libraries.
6. **Firmware extras:** Wi‑Fi (UDP) transport, OTA.
7. **Repair `e2e-tests.yml`:** on the `xcode-27` runner every UI query takes tens of seconds
   and most time out (2026-11-21: all four tests failed on the unchanged 9.0.2 app, three of
   four on 9.1). Ideas, untested: longer `waitForExistence` timeouts and one launch for all
   tests, no screen recording (the artifact is 2 GB of video), collecting the in-app `DiagLog`
   instead of `log show` (which holds no FFmpeg or player lines), a smaller simulator window.
