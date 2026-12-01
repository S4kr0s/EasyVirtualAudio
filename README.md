![EasyVirtualAudio](docs/images/banner.jpg)

# EasyVirtualAudio

A small menu-bar app plus a Core Audio driver that give Discord clean virtual microphones fed
from a multi-channel audio interface (built for the Steinberg UR44). It replaces the
LadioCast + BlackHole workaround. Apple Silicon only, no Rosetta; macOS 15 or later.

EasyVirtualAudio is not affiliated with Discord or Steinberg.

![The menu bar panel: live status, the audio interface with its input meters, and three virtual mics](docs/images/1-panel.jpg)

## Why Discord stutters with the UR44

Discord's macOS voice engine still uses the legacy WebRTC capture code
(`audio_device_mac.cc`). It buffers *all* of a device's channels in a ring of 65,536 samples
and, when a read reaches the end of that ring, only uses the first contiguous part, truncated to
whole frames. If the device's channel count doesn't divide 65,536 — the UR44 has **6** inputs —
every wrap shifts the channel alignment: Discord hears inputs 1/2, then 5/6, then 3/4, switching
about every 228 ms at 48 kHz. That is the chopping. It is not a Float32→Int16 problem.
Two-channel devices like BlackHole never trigger it.

The fix is a virtual microphone with a power-of-two channel count (stereo, fixed 48 kHz), fed
from the interface. `eva-probe discord-emu` replays Discord's ring logic on any device to show
the difference.

## How it works

```
UR44 ─► app: capture IOProc ─► drift-corrected resampling + gain/pan matrix
                                   │ writes shared memory (no audio output)
                                   ▼
          driver: sample-time-stamped loopback ring, clocked by the driver
                                   │
                                   ▼
          "Virtual Mic 1…8" (2 ch, 48 kHz, input-only) ─► Discord

          optional: monitored mics ─► monitor IOProc ─► your headphones / output device
```

- **Driver** (`Driver/`, C++ on [libASPL](https://github.com/gavv/libASPL), MIT): an
  AudioServerPlugIn with up to 8 visible stereo mic devices that read a loopback ring in shared
  memory (`/daf.ring.v2`). All devices share the driver's clock. Mic slots keep their UIDs
  forever, so Discord remembers your selection. The mic list is stored by coreaudiod and exists
  from boot, before the app runs. A hidden 16-channel "feeder" output device remains as a
  fallback transport if shared memory isn't available.
- **Why shared memory:** Discord's whole-display screen share (ScreenCaptureKit) records what
  every app *plays*, on any device. Writing the virtual mics through an output device made the
  app a player, so your voice ended up in the stream. Writing shared memory isn't playback, so
  screen capture can't hear it. Settings → Diagnostics shows the transport in use. The segment
  is world-writable (it's shared between your user and coreaudiod's), so another local user
  could inject audio into the virtual mics; the driver only ever reads it as samples.
- **Engine** (`Engine/`, C): the realtime path. The source and the virtual device run on
  different clocks; a rate controller (feed-forward from the HAL's rate scalars plus a PI loop on
  the measured latency) drives a Kaiser-windowed sinc resampler, so there are no periodic clicks.
  Realtime functions are compiled with `-Werror=function-effects` (no allocation or locks).
- **App** (`App/`, Swift/SwiftUI): menu-bar UI, routing matrix, driver install, and a
  coordinator that only captures while something uses a virtual mic (or the UI is open).
  Idle means no audio IO and no orange microphone indicator.

![The Routing window: interface inputs (rows) to virtual mics (columns)](docs/images/2-routing.jpg)

![Each routing cell has its own gain and pan](docs/images/3-matrix.jpg)

## Build

Requirements: Apple Silicon, macOS 15+, the Command Line Tools (`xcode-select --install`).
Xcode is not needed.

```sh
make                # driver + app + eva-probe, output in ~/Library/Caches/EasyVirtualAudio/build
make test           # unit tests (Swift Testing)
make test-tsan      # the same with ThreadSanitizer
make driver-test    # load the built driver in-process with a fake HAL host
make swap-test      # driver replacement and recovery, on a temporary folder
make check-strings  # every localized string has an English and a German entry
```

Releases (Developer ID signing, the installer package, notarization and the Sparkle appcast)
are built by `./build.sh --release`; see [docs/RELEASING.md](docs/RELEASING.md).

Build output deliberately lives outside the repository: this folder is in iCloud Drive, whose
File Provider tags bundle directories (which breaks `codesign`) and can stall loading freshly
built binaries. For the same reason, don't run plain `swift build` here; use the make targets
(they pass `--scratch-path`).

### Keeping the microphone permission across rebuilds (optional)

Ad-hoc signed apps get a new identity on every build, so macOS asks for microphone access again.
Sign with any identity in your keychain instead, for example:

```sh
make SIGN_ID="Apple Development: Your Name (TEAMID)"
```

## Install

Download `EasyVirtualAudio-<version>.pkg` from the
[latest release](https://github.com/S4kr0s/EasyVirtualAudio/releases/latest) and open it. It installs the app
into /Applications and the driver into `/Library/Audio/Plug-Ins/HAL`, which restarts the macOS
audio service (sound drops for a moment). Updates arrive through the app's update check.

From source:

```sh
make install-driver   # asks for your password; restarts the macOS audio service
make install-app      # copies the app to /Applications
make run
```

The app can also install or update the driver itself (Settings → Driver).

**Upgrading from an earlier version under the app's old name:** on first launch
EasyVirtualAudio copies its preferences and routing and keeps any settings already saved under
the new name. The driver is now called `EasyVirtualAudio.driver` and replaces the old one, but
keeps its bundle ID and device UIDs, so Discord keeps your selected input. Because the app has a new identity, macOS
asks for microphone access again, and "Launch at login" has to be switched on again in Settings.

1. Allow microphone access when asked; the app needs it to read the interface.
2. Open the menu-bar icon. The interface with the most inputs is selected by default.
3. In Discord → Settings → Voice & Video, choose **Virtual Mic 1** as the input device.
4. Open **Routing…** to send any input to any mic with its own gain and pan. Add more mics with
   **+** (up to 8); each appears as its own input device.
5. To hear a mic live (e.g. one fed from a capture card), click its headphones button. Settings →
   Monitoring picks the output device, channel pair and volume. Use headphones; and note that
   monitored audio is real playback, so a whole-screen share includes it.

Once it works you can remove LadioCast and BlackHole.

## Uninstall

![Settings: launch at login, monitoring, driver status and diagnostics](docs/images/4-settings.jpg)

1. Settings → Driver → **Uninstall…** removes the driver (it asks for your password and restarts
   the audio service). Without the app:
   `sudo /Applications/EasyVirtualAudio.app/Contents/Resources/uninstall-driver.sh`, or
   `make uninstall-driver` from a checkout. Both also remove the driver of an earlier version.
2. Quit EasyVirtualAudio and move it from /Applications to the Trash.
3. Optional clean-up: `defaults delete de.sakros.EasyVirtualAudio` (settings and routing),
   `tccutil reset Microphone de.sakros.EasyVirtualAudio` (the microphone permission) and
   `sudo pkgutil --forget de.sakros.EasyVirtualAudio.app` (the installer's receipt).

## Diagnostics (`eva-probe`)

`~/Library/Caches/EasyVirtualAudio/build/eva-probe`. Commands that read audio need microphone
permission for your terminal app.

| Command | Purpose |
|---|---|
| `list` | All devices, including the hidden feeder |
| `info <device>` | Formats, latency, buffer sizes |
| `config [SLOT=NAME …]` | Show or replace the virtual mics |
| `status` | Driver runtime status: clients per mic, gap counters |
| `procs` | Processes doing audio IO — EasyVirtualAudio should show input only (unless monitoring) |
| `loopback` | Tones through the feeder, checked on every mic (quit the app first) |
| `discord-emu <device>` | Replays Discord's capture ring: 6-ch UR44 ≈ 4 misalignments/s, `mic:0` = 0 |
| `timing <device>` | IO timestamp quality of a device (rate scalar, continuity) |
| `tone-check <device>` | Continuity and drift of a test tone (pair with Settings → test tone) |

`<device>` is a UID, a name fragment, `mic:N` or `feeder`. `make logs` streams the app and
driver logs; `make driver-test` checks the built driver in-process without installing it.

## Troubleshooting

- **Discord hears silence:** check the menu shows "Live — Virtual Mic 1 in use by Discord",
  that microphone access is allowed (System Settings → Privacy & Security → Microphone), and that
  the routing window has a route into that mic.
- **"Receiving digital silence":** microphone access is missing, or the interface is muted.
- **The virtual mics are missing:** the driver isn't installed or coreaudiod hasn't reloaded it.
  `make install-driver`, or reboot.
- **No sound right after installing:** installing restarts the audio service; Discord may need
  you to re-select the input device once.
- Selecting the UR44 directly in Discord will keep stuttering — that's the bug this works around.

## Layout

| Path | Contents |
|---|---|
| `Shared/` | Protocol constants, clock math and loopback ring shared by driver, engine and app |
| `Driver/` | HAL plug-in; `vendor/libASPL` (v3.1.2, MIT); `tests/driver_harness.cpp` |
| `Engine/` | Realtime core, resampler, rate controller, device glue, probe IO helpers |
| `App/Core` | Swift: HAL access, driver client/installer, coordinator, config model |
| `App/UI` | SwiftUI menu bar, routing and settings windows |
| `Tools/eva-probe` | Diagnostics CLI |
| `Tests/DAFTests` | Swift Testing suites, including clock-drift simulations of the realtime core |

SwiftUI's `@State` is a compiler macro whose plugin ships only with Xcode, so the UI keeps its
view state in `AppModel` to stay buildable with the Command Line Tools alone.

## Privacy

EasyVirtualAudio reads your interface only while an app uses a virtual mic, while monitoring,
or when you turn on "Keep capturing" or live meters in Settings. The audio stays on your Mac:
it is not recorded or sent anywhere. The app has no analytics.

Updates use Sparkle. If you allow it (the app asks on the second launch; Settings → Updates
changes it), the app downloads `appcast.xml` from this repository's GitHub Releases once a day,
and "Check for Updates…" does the same on demand. When a newer version is listed, it shows the
release notes that come inside `appcast.xml` and, if you choose to install, downloads the `.pkg`
from GitHub Releases. These requests go to `github.com`, which redirects both downloads to
GitHub's download host `release-assets.githubusercontent.com` (`objects.githubusercontent.com`
for older assets); no other server is contacted. "Version History" in the up-to-date dialog opens
the GitHub Releases page in your browser. They send
no system profile, just what any download sends (your IP address and the app's user agent).

## Thanks

The driver is built on [libASPL](https://github.com/gavv/libASPL) by Victor Gaydov and
contributors (MIT), vendored in `Driver/vendor/libASPL`.

## Support

EasyVirtualAudio is free. If it saves you a headache, you can leave a tip:
<!-- TODO: GitHub Sponsors link -->
<!-- TODO: Ko-fi link -->

## License

GNU General Public License v3.0, see [LICENSE](LICENSE). libASPL (MIT) and the Apple sample
code it contains are listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

---

Made by Sakros · [sakros.de](https://sakros.de)

Part of the **Easy apps** by Sakros: [EasyMove](https://github.com/S4kr0s/EasyMove), [EasyVolume](https://github.com/S4kr0s/EasyVolume), [EasyDisplaySwitcher](https://github.com/S4kr0s/EasyDisplaySwitcher), [EasyVirtualAudio](https://github.com/S4kr0s/EasyVirtualAudio), [EasyMacDSP](https://github.com/S4kr0s/EasyMacDSP), [EasyUnquarantine](https://github.com/S4kr0s/EasyUnquarantine), [EasyLauncher](https://github.com/S4kr0s/EasyLauncher), [EasyKit](https://github.com/S4kr0s/EasyKit).
