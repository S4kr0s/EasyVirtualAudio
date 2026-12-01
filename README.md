![EasyVirtualAudio](docs/images/banner.jpg)

# EasyVirtualAudio

Clean virtual microphones for macOS, fed from the inputs of a multi-channel audio interface.

Plug a 6-channel interface like the Steinberg UR44 into Discord on macOS and your voice chops up
every fraction of a second: Discord's old WebRTC capture code buffers inputs in a 65,536-sample ring,
and because 6 doesn't divide 65,536, every wrap shifts the channels. EasyVirtualAudio replaces the
LadioCast + BlackHole workaround with a small menu bar app and a Core Audio driver that turn the
interface inputs you choose into clean stereo virtual mics for Discord, OBS and anything else.
[The full technical story](docs/WHY.md).

![The menu bar panel with live status, the interface's input meters and three virtual mics](docs/images/1-panel.jpg)

## Features

- **Up to 8 virtual mics**: stereo, 48 kHz, with your own names and stable IDs, so apps remember your
  choice.
- **Routing matrix**: send any interface input to any virtual mic, with its own gain and pan per cell.
- **No clicks**: drift correction and resampling between the interface and the driver.
- **Not in your screen share**: the driver is fed over shared memory, not through an audio output, so
  Discord's whole-screen share doesn't pick up your voice.
- **Only captures when needed**: while an app uses a virtual mic, or while you monitor or watch the
  meters. Idle means no audio running and no orange microphone dot.
- **Monitoring**: listen to any virtual mic on your headphones or any output channel pair, with its
  own volume.

![The Routing window with interface inputs as rows and virtual mics as columns](docs/images/2-routing.jpg)
*The Routing window: interface inputs (rows) sent to virtual mics (columns).*

![Routing matrix cells with gain and pan](docs/images/3-matrix.jpg)
*Each cell has its own gain and pan.*

![Settings with General, Monitoring, Driver, Updates and Diagnostics](docs/images/4-settings.jpg)
*Settings: launch at login, monitoring, the driver, updates and live diagnostics.*

## Download & install

1. Download `EasyVirtualAudio-<version>.pkg` from the [latest release](https://github.com/S4kr0s/EasyVirtualAudio/releases/latest).
2. Open it. The installer is signed with an Apple Developer ID and notarized. It puts
   EasyVirtualAudio in `/Applications` and its Core Audio driver in
   `/Library/Audio/Plug-Ins/HAL/EasyVirtualAudio.driver`, asks for your administrator password once,
   and restarts the macOS audio service, so sound drops for a moment. An old `DiscordAudioFix.driver`
   is removed on the way.
3. **First launch:**
   - Open EasyVirtualAudio and allow **Microphone** access when macOS asks. The app needs it to read
     your audio interface.
   - Click the menu bar icon. The interface with the most inputs is selected.
   - In Discord (**Settings → Voice & Video**), OBS or any other app, pick **Virtual Mic 1** as the
     input.
   - Open **Routing…** to send inputs to your mics, set gain and pan, or add mics with **+**.

Once everything works you can uninstall LadioCast and BlackHole.

### Requirements

- macOS 15 Sequoia or later, Apple Silicon (no Rosetta)
- An audio interface with more than two inputs. Built and tested with a Steinberg UR44; other
  interfaces should work.
- English and German

### Updates

EasyVirtualAudio updates itself with [Sparkle](https://sparkle-project.org). On the second launch it
asks once whether to check for updates automatically. **Check for Updates…** is in the right-click
menu of the menu bar icon and in **Settings → Updates**, where automatic checks can be turned off.
Driver updates come with app updates; **Settings → Driver** shows when the installed driver needs an
update.

### Uninstall

1. **Settings → Driver → Uninstall…** removes the driver (asks for your administrator password and
   restarts the audio service). Without the app:
   `sudo /Applications/EasyVirtualAudio.app/Contents/Resources/uninstall-driver.sh`, or
   `make uninstall-driver` in a source checkout.
2. Quit EasyVirtualAudio and move it to the Trash.

Optional cleanup:

- `defaults delete de.sakros.EasyVirtualAudio` removes settings and routing.
- `tccutil reset Microphone de.sakros.EasyVirtualAudio` resets the microphone permission.
- `sudo pkgutil --forget de.sakros.EasyVirtualAudio.app` removes the installer receipt.

## Privacy

EasyVirtualAudio has no accounts, analytics or telemetry. Your audio stays on your Mac, is never
recorded or sent anywhere, and is only captured while needed.

It contacts only these servers:

| Server | When | Why |
| --- | --- | --- |
| `github.com` | Update check (can be turned off) | Reads `appcast.xml` from the latest release |
| `release-assets.githubusercontent.com` | When you install an update | Downloads the update |

Update checks send no system profile or identifier. Builds from source have no update feed and make
no network connections.

## FAQ

### Discord hears silence.

Check that the panel shows "Live — … in use", that Microphone access is on in **System Settings →
Privacy & Security → Microphone**, and that the Routing window sends something to that mic.

### The panel says "Receiving digital silence".

Microphone access is off for EasyVirtualAudio, or the interface input is muted.

### The virtual mics don't show up.

The driver isn't installed, or `coreaudiod` hasn't loaded it yet. Reinstall it in **Settings →
Driver**, or restart the Mac.

### No sound right after installing.

Installing restarts the macOS audio service. Pick your input in Discord once more.

### Picking the UR44 directly in Discord still stutters.

That's the WebRTC bug EasyVirtualAudio works around. Pick one of the virtual mics instead.

### My voice is in my Discord screen share while monitoring.

Monitoring is real playback to your headphones, so a whole-screen share hears it. Turn monitoring off
(the headphones button) while you share your whole screen.

## Build from source

You need Swift 6: Xcode 26, or the Command Line Tools (`xcode-select --install`).

```sh
make                  # driver, app and eva-probe, into ~/Library/Caches/EasyVirtualAudio/build
make test             # unit tests
make driver-test      # tests the built driver in-process
make install-driver   # installs the driver (asks for your password, restarts the audio service)
make install-app      # copies the app to /Applications
make run
./build.sh --release  # Developer ID release: notarized .pkg and appcast.xml
```

Use the `make` targets rather than plain `swift build`: they set the build folder and bundle the
driver and Sparkle. To keep the microphone permission across rebuilds, sign with a development
identity: `make SIGN_ID="Apple Development: Your Name (TEAMID)"`. The architecture and the `eva-probe`
diagnostics tool are described in [docs/WHY.md](docs/WHY.md), releases in
[docs/RELEASING.md](docs/RELEASING.md).

## Contributing

Bug reports, ideas and pull requests are welcome. Open an
[issue](https://github.com/S4kr0s/EasyVirtualAudio/issues) or read [CONTRIBUTING.md](CONTRIBUTING.md)
first. For security issues see [SECURITY.md](SECURITY.md).
Using a different interface? An issue saying whether it works helps others with the same one.

## Credits & license

Made by **Sakros** ([sakros.de](https://sakros.de)).
The Core Audio driver is built on [libASPL](https://github.com/gavv/libASPL) by Victor Gaydov and
contributors (MIT), in `Driver/vendor/libASPL`. Also built with [EasyKit](https://github.com/S4kr0s/EasyKit)
and [Sparkle](https://sparkle-project.org); see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

<!-- Support: add GitHub Sponsors and Ko-fi links here once they exist. -->

Licensed under the [GNU General Public License v3.0](LICENSE).

*EasyVirtualAudio is not affiliated with Discord or Steinberg. Discord and Steinberg are trademarks of
their owners.*

---

Part of the **Easy apps** by Sakros:
[EasyMove](https://github.com/S4kr0s/EasyMove) · [EasyVolume](https://github.com/S4kr0s/EasyVolume) · [EasyDisplaySwitcher](https://github.com/S4kr0s/EasyDisplaySwitcher) · [EasyVirtualAudio](https://github.com/S4kr0s/EasyVirtualAudio) · [EasyMacDSP](https://github.com/S4kr0s/EasyMacDSP) · [EasyUnquarantine](https://github.com/S4kr0s/EasyUnquarantine) · [EasyLauncher](https://github.com/S4kr0s/EasyLauncher) · [EasyKit](https://github.com/S4kr0s/EasyKit)
