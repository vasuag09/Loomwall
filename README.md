# Loomwall

Your own video as a live macOS wallpaper, and on the **macOS 27 lock screen** and screen saver. Free, open source (MIT), native Swift, with every trick documented.

<p align="center"><img src="docs/demo.webp" width="720" alt="Loomwall playing an aurora video wallpaper"></p>
<p align="center"><sub>Loomwall's wallpaper window, captured directly. Your desktop icons and widgets sit on top of it in real use. The clip is the sample from the release.</sub></p>

## Install

1. Download `Loomwall-0.1.0.zip` from [Releases](https://github.com/vasuag09/Loomwall/releases) (Apple silicon) and unzip it.
2. Move `Loomwall.app` to Applications.
3. The app isn't notarized yet, so the first launch needs **right-click → Open → Open**, or:
   ```bash
   xattr -d com.apple.quarantine /Applications/Loomwall.app
   ```
4. Click the icon in the menu bar → **Choose Video…**. Optional: **Use on Lock Screen & Screen Saver**, then pick the video under "Loomwall" in System Settings → Wallpaper.

Desktop wallpapers need macOS 14+. The lock screen needs macOS 27 and is verified on 27.2 only. Want something to try first? The release includes `loomwall-demo-aurora.mp4`, a 24-second seamless loop generated for this project.

## Features

- Any MP4 / MOV / M4V as a seamless, gapless loop (`AVPlayerLooper`)
- 1080p, 1440p, 4K (and 8K if your Mac can decode it), hardware-decoded HEVC and H.264
- **One decoder for all displays**: a single player feeds every screen, so the video is decoded once however many monitors you have (multi-monitor power not yet measured)
- Auto-pause when on battery, in Low Power Mode, when every display is covered by windows or full-screen apps, when the display sleeps, or when the screen locks
- Never blocks display sleep
- Fill / Fit scaling, mute toggle
- Sets the video's first frame as the system desktop picture so Mission Control and Space switches don't flash your old wallpaper (skipped while a lock-screen video is installed, so it can't replace it)
- Warns about files that may not play (`hev1`-tagged HEVC) or are far bigger than needed (4K H.264, ProRes, >30 fps)
- **Built-in optimizer**: re-encodes any video to HEVC at exactly your display's native resolution, 30 fps max, no audio, on Apple's hardware encoder. No ffmpeg. (A 48 s 4K H.264 clip: 64 MB → 37 MB in 12 s, visually identical, SSIM 0.98.)
- **Your video on the lock screen and as the screen saver** (macOS 27): encodes to Apple's Aerial format and registers it as a native Aerial. See below.
- Launch at login
- A command-line interface for scripting and testing

## Build from source

Needs Xcode 15+ or the Swift Command Line Tools (`xcode-select --install`).

```bash
git clone https://github.com/vasuag09/Loomwall.git
cd Loomwall
./scripts/bundle.sh
open build/Loomwall.app
```

For quick iteration: `swift run` (Launch at Login only works from the bundled `.app`).

Set a video without the menu: `build/Loomwall.app/Contents/MacOS/Loomwall ~/Movies/loop.mp4`, `open -a Loomwall loop.mp4`, or drag the file onto the app icon. Any setting can be overridden for one run, e.g. `-pauseOnBattery NO`.

Open in Xcode: `open Package.swift`.

## Testing

```bash
./scripts/test.sh          # ~2 s (swift-testing; works with Xcode or just the Command Line Tools)
```

31 tests covering the pause policy, window-coverage math, settings parsing (including the `-key NO` command-line regression), video detection, both encoder profiles (codec tag, size, fps cap, no upscaling, Main 10 + temporal layers, progress, cancellation) and Aerial registration against a fake catalog and a throwaway settings domain (Apple's file untouched, override on/off, legacy clean-up). Test videos are generated on the fly; the repo ships no binaries.

Live checks done on macOS 27.2 (MacBook Pro, Apple silicon), observed through the app's log (`log show --predicate 'subsystem == "io.github.vasuag09.loomwall"'`):

| Scenario | Result |
|---|---|
| Window filling the usable screen | pauses within ~1 s, resumes when uncovered |
| Full-screen app in its own Space | pauses, resumes on exit |
| Large window with desktop visible around it | keeps playing (correct) |
| Stage Manager "maximized" window | keeps playing: Stage Manager leaves a strip of wallpaper visible |
| Lock / unlock | pauses on lock, resumes on unlock |
| Aerial on the lock screen | listed in Wallpaper settings, macOS renders it at 24 fps, plays on the lock screen |

`scripts/cover-test.swift` reproduces the window scenarios. Not yet tested: display sleep/wake, Low Power Mode on real hardware, multiple displays, Intel Macs, macOS 14–15.

## Command line

```bash
D=build/Loomwall.app/Contents/MacOS/Loomwall
$D --convert in.mov out.mp4 --long-edge 3024     # or --1080p / --4k
$D --encode-aerial in.mov out.mov                # Aerial format only, no install
$D --install-aerial in.mov --name "My Video"
$D --refresh-aerials
$D --list-aerials
$D --remove-aerials
```

## Lock screen & screen saver (macOS 27)

**Verified on macOS 27.2:** a custom video appears in System Settings → Wallpaper under "Loomwall", plays on the lock screen, and can be the screen saver.

How it works (all undocumented, so any macOS update can break it):

1. **Encode.** HEVC Main 10 with temporal layers (`tscl`/`tsas` sample groups). macOS uses those layers to ramp playback down smoothly, the same as Apple's own Aerials. AVAssetWriter rejects the temporal-layer setting, so Loomwall drives `VTCompressionSession` directly. The hardware encoder takes `BaseLayerFrameRate`, not the `…Fraction` variant, which only works in low-latency mode.
2. **Store.** The video goes where Apple keeps downloaded Aerials: `~/Library/Application Support/com.apple.wallpaper/aerials/videos/<id>.mov`, with a thumbnail in `thumbnails/`.
3. **Register.** Editing Apple's downloaded catalog (`aerials/manifest/entries.json`) does nothing on macOS 27, so Loomwall leaves it untouched. Instead it writes `aerials/custom/entries.json` (Apple's catalog plus a Loomwall category) and sets two hidden settings that WallpaperAerialsExtension honours:
   ```
   defaults write com.apple.wallpaper.aerial AerialManifestLocalPathOverride -string ".../aerials/custom/entries.json"
   defaults write com.apple.wallpaper.aerial AerialManifestForceLocal -bool true
   ```
   No `sudo`, no feature flags, no restart: restarting `WallpaperAgent` and the Aerials extension is enough.
4. **Undo.** Removing the last video deletes the custom catalog and both settings, so macOS goes back to Apple's catalog.

Stress test so far: 10 rapid lock/unlock cycles with the Aerials extension under watch, and no crash, restart or memory growth (one process, 7–17 MB). A longer soak is running with `scripts/soak-monitor.sh`. On each lock the extension logs `Could not obtain ML enhancement result`: macOS tried an optional enhancement on the video and played it without one.

Trade-off: while a Loomwall Aerial is installed, macOS uses the local catalog and won't pull Apple's catalog updates. Run `Loomwall --refresh-aerials` (or relaunch the app) to rebuild from Apple's file. Not tested on macOS 26.

## Power use

Measured on an M4 Pro MacBook Pro, macOS 27.2.1, on AC power, with `powermetrics` (Combined CPU + GPU + ANE power), 30 s per run, each run between two idle baselines:

| Video | Loomwall running | Idle | Cost | Verdict |
|---|---|---|---|---|
| 3840×2160 H.264 24 fps (original, 61 MB) | 609 mW | 277 mW* | +332 ± 329 mW | within noise* |
| 3024×1702 HEVC 24 fps (optimized, 37 MB) | 653 mW | 88 mW | **+565 ± 50 mW** | real |
| 1920×1080 HEVC 24 fps (optimized, 15 MB) | 662 mW | 71 mW | **+592 ± 16 mW** | real |

\* The first idle baseline was still settling (442 mW) right after the command started, so that run's cost can't be separated from noise. Its *running* figure (609 mW) is in line with the others.

What this shows:

- **A live wallpaper costs about 0.6 W** on this machine while it plays. That's the honest number, and why the auto-pause features (covered, battery, lock, sleep) matter most.
- **Re-encoding did not measurably change CPU+GPU power.** All three files cost about 0.6 W running. On Apple silicon, decoding runs on the media engine, which `powermetrics` doesn't report. What's left is mostly compositing the frames to the display, which depends on the display, not the file. The optimizer's measured benefit is **file size (−43% to −77%)**, not power. A media-engine or whole-battery measurement is still needed before claiming more.

### Versus LiveWallpaper (thusvill/LiveWallpaperMacOS)

Same machine and method, measured back to back:

| App | Video | Cost while playing |
|---|---|---|
| LiveWallpaper | 3840×2160 H.264 24 fps (original) | **+325 ± 14 mW** |
| Loomwall | 3024×1702 HEVC 24 fps (optimized) | **+545 ± 14 mW** |

LiveWallpaper rendered a steady 24 fps for the whole run (144 frames displayed every 6 s, none dropped, per its CoreMedia log), and it did so on the *heavier* file. **Loomwall currently uses about 220 mW more to show a video. Finding out why is the top open issue.** Leading suspects: `AVPlayerLooper` keeping a second decoder session warm (two `VTDecoderXPCService` processes appear while Loomwall plays), and differences in how the frames are composited.

Reproduce:

```bash
sudo ./scripts/run-benchmark.sh original.mp4 optimized.mp4     # writes benchmarks/<date>.md and .json
sudo python3 scripts/benchmark.py --manual "OtherWallpaperApp"  # compare any other app
```

The script labels a result "within noise" unless it exceeds twice the drift between its two baselines. Without sudo it falls back to `top` and says the numbers are rough.

## Getting the best performance

Use **Optimize for This Display** in the menu to cut file size (the power effect is unproven; see above). Or, with ffmpeg:

```bash
# 4K, HEVC, 30 fps, no audio, tagged hvc1 so macOS decodes it in hardware
ffmpeg -i input.mp4 -an -vf "scale=3840:-2,fps=30" \
  -c:v libx265 -crf 24 -preset slow -tag:v hvc1 -pix_fmt yuv420p wallpaper-4k.mp4

# 1080p version (use this on 1080p/1440p displays — decoding 4K for a 1080p screen is pure waste)
ffmpeg -i input.mp4 -an -vf "scale=1920:-2,fps=30" \
  -c:v libx265 -crf 24 -preset slow -tag:v hvc1 -pix_fmt yuv420p wallpaper-1080p.mp4

# Only fixing an hev1 tag (no re-encode)
ffmpeg -i input.mp4 -c copy -tag:v hvc1 output.mp4
```

Rules of thumb: HEVC over H.264, 24–30 fps, no audio track, match the resolution to your display. These keep files small and always hardware-decodable.

## How it works

| File | Role |
|---|---|
| `WallpaperWindow.swift` | One borderless, click-through window per display at `kCGDesktopWindowLevel` (above the system wallpaper, below desktop icons). Its backing layer is an `AVPlayerLayer`. |
| `WallpaperEngine.swift` | One `AVQueuePlayer` + `AVPlayerLooper` shared by every window. Owns the pause policy and listens for screen, power, sleep, lock and occlusion changes. |
| `PowerMonitor.swift` | IOKit power-source notifications + Low Power Mode. |
| `VideoInfo.swift` | Reads resolution / codec / fps and produces power warnings. |
| `StillFrame.swift` | Extracts frame 0 and sets it as the system desktop picture. |
| `Transcoder.swift` | Hardware HEVC encoding: AVAssetWriter for wallpapers, VTCompressionSession with temporal layers for Aerials. |
| `AerialInstaller.swift` | Registers/removes Aerials in Apple's catalog; backup and re-injection. |
| `CLI.swift` | Command-line interface. |
| `AppDelegate.swift` | Menu bar UI. |

## Known limitations

- Lock screen support relies on undocumented files and settings; verified on macOS 27.2 only.
- One video for all displays (per-display videos are on the roadmap).
- Distributed unsigned. After downloading a release: `xattr -d com.apple.quarantine /Applications/Loomwall.app`.

## Roadmap

- [ ] Per-display videos
- [ ] Playlist / rotation on a timer
- [x] Built-in converter to HEVC at native display resolution
- [x] Aerial-format encoder (HEVC Main 10 + temporal layers)
- [x] Lock screen / screen saver on macOS 27 (`aerials/custom/` catalog + override settings)
- [x] Published power benchmark (own videos)
- [x] Benchmark vs. LiveWallpaper (Loomwall currently loses by ~220 mW)
- [ ] Close the power gap with LiveWallpaper
- [ ] Media-engine / battery-drain measurement
- [ ] Homebrew cask, signed + notarized releases

## License

MIT
