# Bass Player — the idiot's guide

From empty box to bass in the room, in order. Do the steps top to bottom; each one assumes the
previous ones are done. Expect about two evenings: one for hardware and flashing, one for
installing the apps and tuning.

---

## 0. What you're building

```
Jellyfin or Plex ──Wi‑Fi──▶ Vision Pro / Apple TV app ──Bluetooth LE──▶ ESP32 box ──RCA──▶ powered sub
                                     │
                                     └──▶ AirPods / audio pods / TV sound (everything else)
```

The app plays the film, keeps all the sound on the headset (or TV), and sends only the deep
bass to a tiny Bluetooth receiver wired to your sub.

---

## 1. Shopping list

| Item | Why | Rough UK price |
|---|---|---|
| **ESP32-A1S Audio Kit** (AI-Thinker, ES8388 version) | The receiver. Has the DAC built in. | £12–15 |
| **Raspberry Pi official micro-USB power supply** (5.1 V 2.5 A) | Clean 5 V for the ESP32. Cheap chargers hum. | £8 |
| **3.5 mm stereo jack → 2× RCA cable** (1–3 m) | ESP32 line out → sub input | £5 |
| **Ground-loop isolator** (3.5 mm or RCA) | Only if the sub hums once connected. Buy later if needed. | £8 |
| Micro-USB **data** cable | For flashing. Some charging cables have no data wires. | £3 |
| A computer (Windows/Linux/Mac) on the same Wi‑Fi as the headset | For flashing and sideloading | — |

Already have: Apple Vision Pro and/or Apple TV 4K, a powered subwoofer with an RCA/line input,
a Jellyfin or Plex server with your films.

**Which ESP32-A1S?** Listings say "ESP32-Audio-Kit" or "ESP32-A1S". Make sure the photos show
an **ES8388** chip near the headphone jack (the older AC101 version isn't supported).

---

## 2. Flash the receiver

You only do this once.

1. Install **Python 3** if you don't have it, then in a terminal:
   `pip install esptool`
2. Go to the [latest release](https://github.com/muzam2/vision-bass-player/releases/latest) and download the three files ending in
   **`-esp32-a1s.bin`** (bootloader, partitions, bass-receiver).
3. Plug the A1S into the computer with the **data** micro-USB cable, using the USB port
   nearest the two small buttons (that's the serial one; the other port is power only).
4. Find the port: Windows → Device Manager → Ports (e.g. `COM5`); Linux → `ls /dev/ttyUSB*`;
   Mac → `ls /dev/cu.usb*`. On Windows, if the board shows as "CP2102 USB to UART Bridge
   Controller" with a warning and no COM port, install the Silicon Labs **CP210x Universal
   Windows Driver** (right-click `silabser.inf` → Install) and look again.
5. Flash (replace `COM5` with your port; esptool 4 spells it `write_flash`):
   ```
   esptool --chip esp32 --port COM5 --baud 460800 write-flash \
     0x1000  bootloader-esp32-a1s.bin \
     0x8000  partitions-esp32-a1s.bin \
     0x10000 bass-receiver-esp32-a1s.bin
   ```
   If it says "Failed to connect", hold the **BOOT** button on the board while it retries.
6. Optional check: `pio device monitor -p COM5 -b 115200` (or any serial monitor) should show
   `[codec] ES8388 init ok` and `[boot] BassSub advertising`.

> Prefer building yourself? `pip install platformio`, then in `firmware/esp32-bass-receiver`:
> `pio run -e esp32-a1s -t upload`.

**Test it before the headset.** With the sub wired up (step 3) and Bluetooth on the computer:
`pip install bleak`, then `python tools/receiver_test.py tone` plays a quiet 40 Hz tone and
`python tools/receiver_test.py thumps` plays kick-drum hits. No sound? Check the sub's input
and gain, and that the cable is in the board's 3.5 mm jack.

---

## 3. Wire the receiver to the sub

1. Plug the 3.5 mm end of the cable into the A1S **headphone/line jack**.
2. Plug the RCA ends into the sub's **LFE** or **Line In** (left or right if it only has one).
3. Turn the sub's **gain/volume knob down to about a quarter**. The A1S output is fairly hot.
4. Set the sub's **crossover/low-pass** knob to its highest setting or "LFE/bypass". The app
   already filters everything above 120 Hz; a second filter just makes the bass quieter.
5. Power the A1S from the Raspberry Pi supply, plugged into the **same socket strip as the sub**.
6. Nothing should hum yet. If it does, the ground-loop isolator goes in the 3.5 mm→RCA path.

---

## 4. Install the app on the Vision Pro (no Mac needed)

The stock iloader can't see a Vision Pro (it only talks USB). Use the build with wireless
Vision Pro support from [muzam2/iloader](https://github.com/muzam2/iloader/releases): there is
a Linux build (`.deb`, or a plain binary); on Windows or a Mac it has to be built from source
(its README says how). Steps, in order:

1. Put the headset on, same Wi‑Fi as the computer. Open **Settings → General → Remote Devices**
   and leave that screen up (the headset only announces itself while it's open).
2. Start iloader. The Vision Pro appears under Devices → click it → type the **6-digit code**
   the headset shows → Pair. (Only needed once.)
3. **Add Account** → sign in with your Apple ID (2FA code goes to your other Apple devices).
4. Get the app: [latest release](https://github.com/muzam2/vision-bass-player/releases/latest) → download the file ending in
   **`-visionos-unsigned.ipa`**.
5. In iloader: **Import IPA** → pick the `.ipa`. It signs and installs over Wi‑Fi (about a
   minute). Keep the headset on and awake until it says it is done.
6. On the headset: Settings → General → VPN & Device Management → **Trust** your Apple ID. If
   it asks for **Developer Mode**, turn it on (Settings → Privacy & Security) and let it restart.

Free Apple ID rules: the signature lasts **7 days**, then the app refuses to open. Renew it by
repeating step 5 (settings are kept). Optionally install **SideStore** from iloader (the
button installs the Vision Pro build, 0.7.3); if it signs in with the same Apple
ID, it can renew Bass Player on the headset itself. You can have 3 sideloaded apps at once.

---

## 5. Install the app on the Apple TV

1. On a Linux box, NAS or router that is always on, run **atvloadly** (Docker image
   `bitxeno/atvloadly`). Its README has a one-line `docker run`.
2. Apple TV: Settings → Remotes and Devices → **Remote App and Devices**. Leave it open.
3. Open atvloadly's web page, pick the Apple TV, enter the pairing code.
4. Download the file ending in **`-tvos-unsigned.ipa`** from the same release and upload it
   in atvloadly with your Apple ID. It re-signs it every week automatically.
5. On the Apple TV: Settings → General → Privacy & Security → trust the developer profile.

---

## 6. Connect your media server

Open Bass Player → **Settings** tab (bottom of the side bar).

**Jellyfin:** enter the server address (`http://192.168.x.x:8096`), username and password →
Sign in. The Jellyfin tab opens on **Home**: rows like the Jellyfin/Plex apps (Continue
Watching, Up Next, Recently Added Movies/TV, Recently Released, Recently Watched), each with
**See all**. Switch the top control to **Library** for every poster with the **All / Movies / TV**
filter; search is always in the toolbar. The Plex tab works the same way. Rows update when you
stop a film, or pull down to refresh.

**Plex:** tap **Sign in with plex.tv**. A 4-letter code appears. On your phone go to
**plex.tv/link**, enter the code. Within ~10 s the app shows your servers; pick one. The app
tries every address the server has and uses the first that answers, so it also works when the
router blocks Plex's `plex.direct` names (see Troubleshooting).

Leave **Backend** on **FFmpeg (all formats)**. That plays MKV, DTS, TrueHD, FLAC, AV1, HDR10,
HLG and Dolby Vision profile 8 straight from the original file. (AVPlayer mode is only there
as a fallback and relies on the server transcoding to MP4.)

---

## 7. First play

1. Power the A1S. Its serial log (if attached) says `advertising`.
2. In the app, pick a film. On the Vision Pro the player opens in its **own window** (the
   library stays where it is); on Apple TV it fills the screen. The status chip top-right should
   go **green: "Bass tap · 48000 Hz · 6 ch"** (or 2 ch) within a few seconds.
3. The strip under the library window should say **Sub connected** (also on the Home tab's
   Subwoofer card). If it says Off, tap **Connect sub**; the first time visionOS/tvOS asks for
   Bluetooth permission → Allow.
4. Find an explosion. You should feel it.

If nothing: see Troubleshooting at the bottom.

---

**Sub level while watching:** the speaker button on the player's control bar (also in the
cinema and on the Remote Play strip) sets the sub from −12 to +12 dB, or mutes it, and
takes effect at once. It is saved, and also under Settings → Subwoofer receiver. Above
0 dB very loud passages can clip; turn the sub amp up instead if you need much more.

## 8. Tuning the timing (the bit that matters)

Bass that arrives late feels wrong even when you can't hear why. Two knobs in Settings →
Subwoofer receiver: **Bass lead** and **Receiver delay**.

**The quick way: the calibration videos.** Download `bass-sync-sweep.mp4` and
`bass-sync-steady.mp4` from the [latest release](https://github.com/muzam2/vision-bass-player/releases/latest) and put them
where the app can play them (a NAS share is easiest).

1. Set **Bass lead** and **Receiver delay** to 0.
2. Play **bass-sync-sweep**. You hear a click in the headset and a thump from the sub, four
   times per step. The screen says how early the thump is ("Thump 140 ms early").
3. Note the step where click and thump land together. Set **Bass lead** to that number.
4. Play **bass-sync-steady** to check: click and thump should be one hit.

On the author's Vision Pro the two met between 120 and 160 ms, so Bass lead is 140 ms.

**Without a NAS:** Settings → **Calibrate subwoofer sync & tone…** plays the same click and thump
from the app. Raise or lower **Bass lead** until they are one hit. If you tuned Bass lead this way
with a build from before 24 December 2026, do it again: that test came out about 100 ms too low.
(A lead found with the videos is still right.)

**By ear, with a film:**

| Symptom | Fix |
|---|---|
| Thump lands **before** the picture/sound | Raise **Receiver delay** in 10 ms steps |
| Thump lands **after** | Raise **Bass lead** in 10 ms steps (FFmpeg backend only). This holds the headset's own audio and picture back by that much so the sub catches up. |
| Can't tell | Use a film with a clean single hit (a door slam, a drum) and loop it. Start with **Bass lead 140 ms**, then nudge. |

Expected result: Bass lead somewhere around 120–160 ms, Receiver delay 0. Once set it stays set; both values are
remembered per device, so tune the Apple TV separately (it has its own audio latency).

**Level:** set the sub's gain so bass is felt, not heard as a separate boom. If the receiver's
line out clips (fuzzy, distorted thumps), turn the sub gain **up** and ask me to drop the DAC
output level a few dB in firmware.

**Diagnostics** (Settings → Diagnostics): "Packets dropped" should stay near 0, "Receiver
buffer" should sit around 60–80 samples and not drift, "Underruns" should not climb while
playing. If buffer drifts steadily, the receiver's drift control isn't keeping up; tell me.

**Smoother video, experimental** (Settings → Diagnostics, FFmpeg player only):

- **Timestamped frame pacing**: off = as before. On = the app queues each picture a moment
  ahead and the system shows it in time with the sound, so a busy app should no longer cost
  frames. You can flip it while a film plays; it takes effect within a second. The cinema
  screen, Dolby Vision profile 5 and some 10-bit video keep the old way. If the picture
  stutters, freezes or drifts from the sound with it on, switch it off and send the log.
- **Stall test (blocks the main thread)**: for testing only. It freezes the app's controls for
  a fifth of a second every two seconds while a film plays, to see whether the picture
  survives. It is always off again when the app starts.

To compare the two: turn on "Stream log live to computer", play a 60 fps video in a window,
turn the stall test on, watch for 30 s, turn timestamped frame pacing on, watch for 30 s
more. Then switch the stall test off.

---

## 9. Using two devices with one sub

Nothing to configure. The receiver accepts both the Vision Pro and the Apple TV at once and
plays whichever one is **currently sending**. Pause on one, press play on the other, and the sub
follows within about 1.5 s.

---

## 10. The immersive cinema screen (Vision Pro)

In the player, the bottom bar has **Cinema screen**. Tap it: the room goes black and a large
screen appears 3 m in front of you.

- **Move it:** pinch-and-drag the screen. Up/down and nearer/further as expected; sideways
  swings it around you.
- **Resize:** pinch with both hands and spread.
- **Tilt:** two-hand rotate. For lying in bed, tilt it so the top leans away and raise Height.
- **Fine control:** the slider icon next to the button opens Width / Distance / Height /
  Tilt / Curve sliders and a Reset.
- **Picture upside down?** Toggle **Flip vertically** once; it's remembered.
- **Full immersion** is on by default (black everywhere, nothing of the room). Turn it off to
  keep the black dome but see your hands via passthrough.
- **HDR output** on by default. If HDR films look washed out or too dark on the big screen,
  toggle it off and tell me which film; that's a colour-space tweak on my side.

The audio and the bass link are unaffected by the screen; it only changes where the picture is.

---

## 10a. Cinema screen tips

- **Recentre** (slider icon → Recentre) puts the screen straight ahead of wherever you're
  looking, at your current eye height. Do it after lying down, then raise **Tilt**.
- **Picture** sliders adjust brightness/contrast/saturation; **HDR boost** lifts dim HDR films.
- **Room dim** lets some passthrough through when full immersion is off.
- **VR 180°/360°** videos are detected from the file name (`180`, `360`, `_LR`, `_TB`…). If
  not, the player's **Projection** menu sets it. Recentre resets the forward direction.
- Films resume where you stopped (local memory plus the server's own position) and the next
  episode autoplays; both are switches in Settings → Playback, next to the sleep timer.

## 10b. 3D films

Nothing to set up. The library badge shows what was detected (e.g. "3D Half SBS"). If a 3D
rip isn't detected, or detected wrongly, use the **3D** menu in the player to pick the packing.

- On the **flat window** and on **Apple TV** you see one eye, correctly proportioned.
- On the Vision Pro **cinema screen** you get real 3D. If depth looks inverted (things pop the
  wrong way), the file is probably right-eye-first: pick the other half/full variant and tell
  me; a left/right swap toggle is a one-line addition.
- **Apple spatial videos / MV-HEVC** (iPhone 15 Pro+, Vision Pro recordings, Apple TV+ 3D)
  play 3D on the cinema screen too, via Apple's own pipeline.
- **Blu-ray 3D ISOs / MVC MKVs** play as 2D for now. To get them in 3D, convert once to
  half-SBS on your server: on Linux, `mvctools` from https://github.com/brunoga/bdtools
  (`mvctools convert disc.iso out.mkv` keeps audio and subtitles); on Windows with an Intel
  iGPU, BD3D2MK3D (uses FRIM). Native MVC playback in the app is on the roadmap.

## 10c. Play straight off the NAS (no media server)

**NAS** tab → **Add share** (also in Settings → NAS). Two kinds:

- **SMB** (Synology, QNAP, TrueNAS, Unraid, Windows shares): address `nas.local` or
  `192.168.1.20` lists the shares as folders; `192.168.1.20/video` opens one share directly.
  Username/password as for the NAS; leave blank for guest. The first time, visionOS/tvOS asks
  for Local Network access → Allow.
- **WebDAV / HTTP**: the full URL of the WebDAV folder (Synology: `https://nas:5006/video`),
  or any web server folder with directory listing turned on.

Then browse folders and tap a video. Everything the FFmpeg backend plays from Jellyfin plays
here too (MKV, DTS, HDR, 3D by file name). Blu-ray ISOs don't play; use MakeMKV first.

## 10d. YouTube

**YouTube** tab. There is no feed (YouTube switched off its anonymous Trending page), so the
screen opens on a search box plus your recent searches. Type a search, or **Paste** a video
link, and tap a result. Streams are fetched from YouTube's player API at play time, so there
are no ads; SponsorBlock skips sponsor segments (slider icon in the toolbar, or Settings →
YouTube, to turn off). The sub works exactly as with films.

Quality goes up to 4K, in HDR when the video has it. If 4K stutters on your Wi‑Fi, lower
Settings → YouTube → **Max quality**; if HDR looks wrong or stutters, turn off **HDR when
available**.

If YouTube suddenly stops playing ("no playable streams"), YouTube changed something on their
side; the fix is updating the client identities in `InnerTubeClient.swift` from yt-dlp.

## 10e. PlayStation (Remote Play)

Play your PS5 (or PS4) on the headset, on your home network. No PlayStation Network sign-in
in the app; game sound goes to the sub like a film's.

**Before the first time**
1. On the PS5: Settings → System → Remote Play → **Enable Remote Play** on. For waking it
   from rest mode: Settings → System → Power Saving → Features Available in Rest Mode →
   **Stay Connected to the Internet** and **Enable Turning On PS5 from Network** on.
2. Plug the PS5 into the router with a cable if you can.
3. Pair the DualSense with the headset: put it in pairing mode (hold **PS + Create** until
   the light flashes), then headset Settings → Bluetooth.
4. Find the PS5's address: Settings → Network → **View Connection Status** (IPv4 Address).

**Add and pair (once)**
1. **PlayStation** tab → type the address → **Add console**.
2. *Jailbroken PS5:* have the ELF loader running (port 9021) and your account activated
   with offact. Tap **Download payload and get PIN**. The app fetches idlesauce's
   `rp-get-pin.elf` from GitHub, sends it to the PS5, reads the PIN and account ID back and
   pairs. If the download fails, put `rp-get-pin.elf` in Files and use
   **Use a payload file…**.
3. *Otherwise:* on the PS5 open Settings → System → Remote Play → **Link Device**, type the
   8-digit number and your account ID (base64, 0x… hex as OffAct shows it, or the number) and tap **Pair**.
   The number expires after five minutes.

**Play**
- To rename a console, open it and change **Name**. Clear the field to get its own name back.
- Open the console → **Play**. If it is in rest mode, the app wakes it first (up to ~40 s).
- The stream opens in its own window. **Cinema** moves it to the big screen; leaving the
  cinema brings the window back. **Rest mode** puts the PS5 to sleep. Closing the window
  ends the session.
- Stream settings are on the PlayStation tab: 1080p 60 fps H.265 is the default; drop to
  720p or set a bitrate if Wi‑Fi stutters. **Stats** in the window shows fps, lost frames
  and the audio buffer.
- If the controller does nothing, look at the stream window (or open the cinema) so the
  app has focus; the system uses the controller for its own menus otherwise.
- The controller's own **PS** button opens the Vision Pro's menu (visionOS keeps it). Use the
  **PS** button on the stream's control strip, or on the cinema panel, to reach the console's
  home screen.
- **4K upscaling (MetalFX)** in the stream settings sharpens the 1080p stream to 4K with
  Apple's MetalFX upscaler, SDR and HDR. It takes effect on the next connect; turn it off if
  the headset runs hot.

Game bass reaches the sub about 100 ms after the picture (games can't be delayed the way
films are). Turn the sub down for fast games if that bothers you.

## 10f. Picture adjustment

**Settings → Picture adjustment** has brightness, contrast, saturation, gamma and sharpness.
The same settings apply to films and Remote Play, in the window and on the cinema screen, SDR
and HDR, and changes show straight away. You can also reach them from **Picture** on the
Remote Play strip, **Picture adjustment** on the cinema panel, and the cinema's screen
settings. Gamma above 1 darkens the mid-tones; below 1 lifts them. **Reset picture** puts
everything back; at the neutral values no processing happens at all.

Not covered: Dolby Vision profile 5 films and software-decoded formats (drawn by the app's
own Metal shader).

**4K upscaling for films and YouTube** (Settings → Picture, off by default) sharpens anything
below 4K in the film player with Apple's MetalFX upscaler, keeping the film's shape (a 2.39:1
film goes to 3840×1608); 4K sources are left alone. It costs GPU time and memory on every
frame — turn it off if the headset runs warm. Remote Play has its own switch.

## 10g. Nuvio

The **Nuvio** tab works like [Nuvio](https://github.com/tapframe/NuvioMobile) itself: it is
a front end for Stremio addons.

1. **Addons** (top right) → paste an addon's link and **Install addon**. In Nuvio the links
   are under Settings → Addons; configurable addons (AIOStreams, Torrentio, debrid addons)
   show theirs on their configure page, and `stremio://` install links work too. Cinemeta
   (titles and search) is there from the start; you need at least one **stream** addon.
2. The tab shows each addon's catalogues as rows; search covers every addon that can search.
3. Open a film (streams are listed under it) or a series (pick a season and an episode).
   Streams are grouped by addon; tap one and it plays in Bass Player, with the sub.

Bass Player plays direct links (debrid, Usenet, HTTP). For **torrent** results, set up
**Debrid** in the Addons sheet: pick Real-Debrid, TorBox or Premiumize and paste your API
key (kept in the Keychain; **Save and check** tests it). Tapping a torrent stream then asks
that service for a direct link to the file (the episode's file, for season packs) and plays
it — nothing is downloaded or shared from the headset. Torrents the service hasn't cached
say so; pick another stream. Without debrid, torrent streams are greyed out. Resume and Continue Watching follow the title, not the link,
and fetch a fresh link from the same addon when you come back. Nuvio's own account (synced
addons and library) lives on Nuvio's private server, so addons are added here by link.

The Nuvio app can also hand a stream over: in its player settings choose the external player
**Outplayer** (Bass Player answers to it; VidHub works too but sends no title). Anything else
can use `bassplayer://play?url=<stream>&title=<name>&sub=<subtitle url>`.

## 11. Troubleshooting

| Problem | Check |
|---|---|
| Sub never shows "connected" | Is the A1S powered and showing `advertising` on serial? Bluetooth permission granted to the app? Only two devices can be connected; power-cycle the A1S to clear stale ones. |
| Connected, chip green, no bass | Sub gain up? Cable in the headphone jack, not the mic jack? Sub crossover at max? Try **Mute sub** off/on. |
| Status chip stays "Bass tap off" | Backend is AVPlayer and the stream is HLS/transcoding; switch Backend to FFmpeg. |
| Hum from the sub | Same socket strip for both; then ground-loop isolator on the RCA lead; then try battery power on the A1S (JST connector). |
| Film won't open (FFmpeg) | Jellyfin: check the user has access to the library. Plex: the chosen server connection might be a remote relay; pick the server again from Settings when on the same LAN. |
| Plex: "A server with the specified host name could not be found" | Your router refuses to resolve Plex's `*.plex.direct` names to a LAN address (DNS-rebinding protection; OpenWrt does this by default). The app now falls back to the plain IP by itself. To fix it at the router too (OpenWrt): add `plex.direct` to dnsmasq's *Domain whitelist* / `rebind_domain`. |
| NAS shows no files | Enter just the host (`192.168.1.20`): the shares appear as folders. If a share still looks empty, it needs a username/password. |
| App won't open after a week | The free-ID signature expired. In iloader: Import IPA again (settings are kept). On Apple TV check atvloadly is still running. |
| Bass stutters | Keep the A1S within ~5 m line-of-sight of the headset; move it away from the Wi‑Fi router; check "Packets dropped" in Diagnostics. |
| PlayStation: "Not answering" | Same network as the headset? Remote Play enabled? Check the address again on the PS5 (Settings → Network → View Connection Status); it can change after a router restart. Guest Wi‑Fi and client isolation block it. |
| PlayStation: pairing refused | The PIN expired (five minutes) or the account ID isn't the user signed in on the PS5. With the payload, send it again for a fresh PIN. |
| PlayStation: picture freezes or blocks | Lower resolution or bitrate on the PlayStation tab; cable the PS5; keep the headset near the router. |
| `ES8388 init FAILED` on serial | You have the AC101 variant of the A1S. Build the `esp32dev` firmware and use a £6 PCM5102A board instead (wiring in `src/main.cpp`). |

---

## 12. Updating

New versions appear on the [releases page](https://github.com/muzam2/vision-bass-player/releases/latest). Reinstall the `.ipa` the same
way as before (iloader → Import IPA; your settings are kept); reflash the firmware only when the
release notes say the firmware changed. Builds of every change in between are under the repo's
Actions tab (sign in to GitHub to download them).
