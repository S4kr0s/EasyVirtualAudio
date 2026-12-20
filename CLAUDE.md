# EasyVirtualAudio

Menu-bar app (formerly DiscordAudioFix) (`App/`) plus a Core Audio driver (`Driver/`, libASPL in `Driver/vendor`) and a C engine (`Engine/`, `Shared/`). Apple Silicon, macOS 15+. GPL-3.0. Background: `README.md`; code rules: `CONTRIBUTING.md`.

- Build and test only through make: `make`, `make test` (47 tests; `FILTER=<suite>` for a subset), `make test-tsan`, `make driver-test`, `make swap-test`, `make release-test`, `make check-strings`. Output lives in `~/Library/Caches/EasyVirtualAudio/build`; never run plain `swift build` here (the make targets pass `--scratch-path`).
- Releases: `./build.sh --release` (Developer ID, .pkg, notarization, appcast); see `docs/RELEASING.md`. Rehearse with `--unsigned-pkg --skip-notarize` and throwaway Sparkle keys outside the repo. About, updates and diagnostics come from EasyKit 1.x (`App/UI/AppInfo.swift`); `make` embeds Sparkle.framework with EasyKit's `Scripts/embed-sparkle.sh`.
- `make install-driver`, `make install-app`, `make reset-tcc` change the system and ask for an admin password: run them only when Philipp asks.
- User-visible strings are localized (en, de); `make check-strings` and `LocalizationTests` check them. Rules: `CONTRIBUTING.md`.

<!-- tix:agents:begin -->
tix holds this repo's tickets. Use it only when Philipp mentions tix or a ticket, or in a tix run (`TIX_RUN` or `TIX_BATCH` set, or a folder under `~/Projects/.tix-wt`); otherwise work on a branch with a PR to main. In a tix run, run `tix claim <id>`; it prints your steps. Coordinators: `tix procedure coordinator --project EVA`.
<!-- tix:agents:end -->
