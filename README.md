![EasyVirtualAudio](docs/images/banner.jpg)

# EasyVirtualAudio

Clean virtual microphones for macOS, fed from a multi-channel audio interface.

If you plug a 6-channel interface like the Steinberg UR44 into Discord on macOS, your voice chops up every fraction of a second. Discord's legacy WebRTC capture code buffers all inputs in a 65,536-sample ring; because 6 doesn't divide 65,536, every wrap shifts the channel alignment. EasyVirtualAudio replaces the LadioCast + BlackHole workaround with a small menu-bar app and a Core Audio driver that turns chosen interface inputs into clean stereo virtual mics for Discord, OBS, and anything else. ([Read the full technical breakdown](docs/WHY.md).)

![The menu bar panel: live status, the audio interface with input meters, and three virtual mics](docs/images/1-panel.jpg)
*The menu bar panel showing live status, interface input meters, and three virtual mics.*

## What it does

- Creates up to 8 stereo 48 kHz virtual microphones with custom names and persistent IDs so apps remember your selection.
- Feeds the driver over shared memory instead of an audio output, so Discord whole-screen shares don't pick up your voice.
- Drift-corrects and resamples between your interface and the virtual driver so there are no periodic clicks.
- Captures only on demand while an app uses a virtual mic (or while monitoring / viewing meters) — idle means no audio IO and no orange microphone indicator.
- Shows live input meters in the menu bar panel, in English and German.

### Per-input routing matrix

- Route any interface input to any virtual mic, with independent gain and pan per cell.

![The Routing window: interface inputs as rows, virtual mics as columns](docs/images/2-routing.jpg)
*The Routing window: interface inputs (rows) mapped to virtual mics (columns).*

![Close-up of routing matrix cells showing gain and pan controls](docs/images/3-matrix.jpg)
*Each cell in the routing matrix has its own gain and pan.*

### Monitoring, driver management & diagnostics

- Monitor any virtual mic live to your headphones or any output channel pair, with its own volume control.
- Manage launch at login, driver installation, updates, and live diagnostics from Settings.

![Settings: launch at login, monitoring output and volume, driver status, and diagnostics](docs/images/4-settings.jpg)
*Settings: launch at login, monitoring output and volume, driver status, updates, and diagnostics.*

## Download & install

Download `EasyVirtualAudio-1.0.0.pkg` from the [latest release](https://github.com/S4kr0s/EasyVirtualAudio/releases/latest) and open it.

The installer is signed with an Apple Developer ID and notarized, so it opens without Gatekeeper warnings. It installs EasyVirtualAudio into `/Applications` and its Core Audio driver into `/Library/Audio/Plug-Ins/HAL`. It asks for your administrator password once and restarts the macOS audio service, so sound drops for a moment.

### First launch

1. Open EasyVirtualAudio from `/Applications` and allow **Microphone** access when macOS asks — the app needs it to read your audio interface.
2. Click the menu bar icon. Your interface with the most inputs is selected by default.
3. In Discord (**Settings → Voice & Video**), OBS, or any other app, pick **Virtual Mic 1** as your input device.
4. Open **Routing…** to route inputs into your mics, adjust gain and pan, or add more virtual mics with **+**.

Once everything works, you can uninstall LadioCast and BlackHole.

### Uninstall

1. Open **Settings → Driver → Uninstall…** (asks for your administrator password and restarts the audio service briefly). Without the app: `sudo /Applications/EasyVirtualAudio.app/Contents/Resources/uninstall-driver.sh`, or `make uninstall-driver` from a source checkout.
2. Quit EasyVirtualAudio and move it from `/Applications` to the Trash.

Optional cleanup:

- `defaults delete de.sakros.EasyVirtualAudio` removes saved settings and routing.
- `tccutil reset Microphone de.sakros.EasyVirtualAudio` resets the microphone permission.
- `sudo pkgutil --forget de.sakros.EasyVirtualAudio.app` removes the installer receipt.

## Requirements

- macOS 15 or later
- Apple Silicon (no Rosetta)
- A multi-channel audio interface — built and tested with the Steinberg UR44 / UR44C (other interfaces should work)
- Available in English and German

## Updates

Updates are built in. EasyVirtualAudio checks GitHub Releases via Sparkle and offers new versions automatically, and there is also a **Check for Updates…** menu item. Driver updates install through the updater as well.

## FAQ & troubleshooting

- **Discord hears silence:** Check that the menu bar panel shows "Live — … in use", that Microphone access is allowed in **System Settings → Privacy & Security → Microphone**, and that the Routing window has a route into that mic.
- **"Receiving digital silence":** Microphone access is off for EasyVirtualAudio, or your interface input is muted.
- **The virtual mics don't show up:** The driver isn't installed or `coreaudiod` hasn't reloaded it. Reinstall from **Settings → Driver**, or reboot.
- **No sound right after installing:** Installing restarts the macOS audio service; re-select your input device once in Discord.
- **Selecting the UR44 directly in Discord still stutters:** That's the WebRTC bug EasyVirtualAudio works around — choose one of the Virtual Mics instead.
- **My voice shows up in a Discord screen share when monitoring:** Monitored audio is real playback to your headphones, so whole-screen capture includes it. Turn monitoring off (the headphones button) while sharing your whole screen.

## Building from source

Requires Apple Silicon, macOS 15+, and the Command Line Tools (`xcode-select --install`). Xcode itself is not needed.

```sh
make                # build driver, app, and eva-probe into ~/Library/Caches/EasyVirtualAudio/build
make test           # unit tests (Swift Testing)
make driver-test    # test the built driver in-process
make install-driver # install the driver (asks for password; restarts audio service)
make install-app    # copy the app to /Applications
make run
```

Use the `make` targets rather than plain `swift build` (they configure the scratch path and bundle the driver and Sparkle). To keep the macOS microphone permission across local rebuilds, sign with a development identity in your keychain: `make SIGN_ID="Apple Development: Your Name (TEAMID)"`.

For architecture details and the `eva-probe` diagnostics CLI, see [docs/WHY.md](docs/WHY.md). For signed releases, see [docs/RELEASING.md](docs/RELEASING.md).

## Privacy

EasyVirtualAudio has no telemetry, no accounts, and no analytics. Your audio stays on your Mac, is never recorded or sent anywhere, and is only captured while needed; optional Sparkle update checks only contact GitHub Releases.

## Credits & thanks

The Core Audio driver is built on [libASPL](https://github.com/gavv/libASPL) by Victor Gaydov and contributors (MIT), vendored in `Driver/vendor/libASPL`. See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for libASPL, its Apple sample-code notices, EasyKit, and Sparkle.

<!-- Support: add GitHub Sponsors and Ko-fi links here once they exist. -->

## License

GNU General Public License v3.0 — see [LICENSE](LICENSE).

EasyVirtualAudio is not affiliated with Discord or Steinberg. Discord and Steinberg are trademarks of their respective owners.

---

Made by Sakros · [sakros.de](https://sakros.de)

Part of the **Easy apps** by Sakros: [EasyMove](https://github.com/S4kr0s/EasyMove), [EasyVolume](https://github.com/S4kr0s/EasyVolume), [EasyDisplaySwitcher](https://github.com/S4kr0s/EasyDisplaySwitcher), [EasyVirtualAudio](https://github.com/S4kr0s/EasyVirtualAudio), [EasyMacDSP](https://github.com/S4kr0s/EasyMacDSP), [EasyUnquarantine](https://github.com/S4kr0s/EasyUnquarantine), [EasyLauncher](https://github.com/S4kr0s/EasyLauncher), [EasyKit](https://github.com/S4kr0s/EasyKit).
