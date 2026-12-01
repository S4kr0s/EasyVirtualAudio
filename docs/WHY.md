# How EasyVirtualAudio works (and why Discord stutters)

## Why Discord stutters with 6-channel interfaces

Discord's macOS voice engine still uses the legacy WebRTC capture code (`audio_device_mac.cc`). It buffers *all* of a device's channels in a ring of 65,536 samples and, when a read reaches the end of that ring, only uses the first contiguous part, truncated to whole frames.

If the device's channel count doesn't divide 65,536 — the Steinberg UR44 has **6** inputs — every wrap shifts the channel alignment: Discord hears inputs 1/2, then 5/6, then 3/4, switching about every 228 ms at 48 kHz. That is the chopping. It is not a Float32-to-Int16 problem, and two-channel devices like BlackHole never trigger it.

The fix is a virtual microphone with a power-of-two channel count (stereo, fixed 48 kHz), fed from the interface. `eva-probe discord-emu` replays Discord's ring logic on any device to show the difference.

## Architecture

```
Interface ─► app: capture IOProc ─► drift-corrected resampling + gain/pan matrix
                                       │ writes shared memory (no audio output)
                                       ▼
             driver: sample-time-stamped loopback ring, clocked by the driver
                                       │
                                       ▼
             "Virtual Mic 1…8" (2 ch, 48 kHz, input-only) ─► Discord / OBS / …

             optional: monitored mics ─► monitor IOProc ─► your headphones / output device
```

- **Driver** (`Driver/`, C++ on [libASPL](https://github.com/gavv/libASPL), MIT): an AudioServerPlugIn with up to 8 visible stereo mic devices (48 kHz) that read a loopback ring in shared memory. All devices share the driver's clock. Mic slots keep their UIDs permanently, so Discord and other apps remember your selection. The mic list is stored by `coreaudiod` and exists from boot, before the app runs. A hidden 16-channel "feeder" output device remains as a fallback transport if shared memory isn't available.
- **Why shared memory:** Discord's whole-display screen share (ScreenCaptureKit) records what every app *plays*, on any output device. Feeding virtual mics through an output device made the app a player, so your own voice ended up in the screen share. Writing to shared memory isn't audio playback, so screen capture cannot hear it. Settings → Diagnostics shows the transport in use. Because the shared-memory segment is shared between your user and `coreaudiod`, it is world-writable, meaning another local user could inject audio samples into the virtual mics; the driver only ever reads it as audio samples.
- **Engine** (`Engine/`, C): the realtime path. The interface and the virtual driver run on different clocks; a rate controller (feed-forward from the HAL's rate scalars plus a PI loop on the measured latency) drives a Kaiser-windowed sinc resampler so there are no periodic clicks. Realtime functions are compiled with `-Werror=function-effects` (no allocations or locks).
- **App** (`App/`, Swift/SwiftUI): menu-bar UI, routing matrix, driver installer, and a coordinator that only captures while an app uses a virtual mic, while monitoring, or when live meters / "Keep capturing" are enabled. Idle means no audio IO and no orange microphone indicator.

## Diagnostics (`eva-probe`)

When built from source, `eva-probe` is placed in `~/Library/Caches/EasyVirtualAudio/build/eva-probe`. Commands that read audio need microphone permission for your terminal app.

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

`<device>` is a UID, a name fragment, `mic:N`, or `feeder`. `make logs` streams the app and driver logs; `make driver-test` checks the built driver in-process without installing it.
