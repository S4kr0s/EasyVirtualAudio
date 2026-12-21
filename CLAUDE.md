# EasyVirtualAudio

Menu-bar app (formerly DiscordAudioFix) (`App/`) plus a Core Audio driver (`Driver/`, libASPL in `Driver/vendor`) and a C engine (`Engine/`, `Shared/`). Apple Silicon, macOS 15+. GPL-3.0. Background: `README.md`; code rules: `CONTRIBUTING.md`.

- Build and test only through make: `make`, `make test` (47 tests; `FILTER=<suite>` for a subset), `make test-tsan`, `make driver-test`, `make swap-test`, `make release-test`, `make check-strings`. Output lives in `~/Library/Caches/EasyVirtualAudio/build`; never run plain `swift build` here (the make targets pass `--scratch-path`).
- Releases: `./build.sh --release` (Developer ID, .pkg, notarization, appcast); see `docs/RELEASING.md`. Rehearse with `--unsigned-pkg --skip-notarize` and throwaway Sparkle keys outside the repo. About, updates and diagnostics come from EasyKit 1.x (`App/UI/AppInfo.swift`); `make` embeds Sparkle.framework with EasyKit's `Scripts/embed-sparkle.sh`.
- `make install-driver`, `make install-app`, `make reset-tcc` change the system and ask for an admin password: run them only when Philipp asks.
- User-visible strings are localized (en, de); `make check-strings` and `LocalizationTests` check them. Rules: `CONTRIBUTING.md`.

<!-- etest:agents:begin -->
This repo's tests run on EasyTests, the home LAN's test runner (`etest`; `etest --help`). Suites (all Mac, no trigger yet):
  - `easyvirtualaudio.package`: `swift test` for the DAFTests package tests (Swift Testing)
  - `easyvirtualaudio.tsan`: the same tests under ThreadSanitizer
  - `easyvirtualaudio.driver`: `make driver-test`, the built HAL plug-in loaded in-process with a fake host
  - `easyvirtualaudio.swap`: `make swap-test`, driver replacement and rollback on a temporary HAL folder (no install, no coreaudiod restart)
  - `easyvirtualaudio.release`: `make release-test`, the release rehearsal (Developer ID signing, so pinned to the Mac mini; publishes nothing)
- `etest run <suite> --wait` from your checkout runs it on the right device against your working tree (uncommitted changes included) and prints the verdict. Prefer it to running the suite by hand.
- Exit codes: 0 pass · 1 test failure (yours to fix) · 2 infra (a device or tool problem, not your code: report it, don't change tests for it) · 3 still running after the wait (`etest wait <run>` picks it up again) · 4 over budget · 5 cancelled.
- After a failure: `etest log <run> [test]`, fix, then `etest rerun <run> --failed --wait`. `etest history <suite> [test]` shows whether a test is flaky or was already failing on main.
<!-- etest:agents:end -->

<!-- tix:agents:begin -->
tix holds this repo's tickets. Use it only when Philipp mentions tix or a ticket, or in a tix run (`TIX_RUN` or `TIX_BATCH` set, or a folder under `~/Projects/.tix-wt`); otherwise work on a branch with a PR to main. In a tix run, run `tix claim <id>`; it prints your steps. Coordinators: `tix procedure coordinator --project EVA`.
<!-- tix:agents:end -->
