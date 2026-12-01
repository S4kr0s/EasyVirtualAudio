# Releasing

A release is one installer package, `EasyVirtualAudio-<version>.pkg` (the app into /Applications,
the driver into `/Library/Audio/Plug-Ins/HAL`), plus `appcast.xml`, the Sparkle feed the app
reads from `releases/latest/download/appcast.xml`.

## Steps

1. Set `VERSION` (X.Y.Z) and add a `## [X.Y.Z]` section to `CHANGELOG.md` (it becomes the
   release notes, shown in the update window from inside `appcast.xml`).
2. Merge to `main`, then push the tag `vX.Y.Z`. `.github/workflows/release.yml` checks that the
   tag matches `VERSION`, builds, signs, notarizes, staples, writes and verifies the appcast and
   publishes the GitHub Release (`scripts/publish-release.sh`). Publishing refuses when the tag
   on GitHub names another commit than the one the app was built from (`--dry-run` only reports
   it), and a release build refuses uncommitted changes and untracked files.

## One-time setup

- A `release` environment in the repository settings, limited to `v*` tags, with Philipp as a
  required reviewer (so a pushed tag waits for approval before it sees a secret), holding the secrets
  listed at the top of `release.yml`: a .p12 with both Developer ID certificates (Application and
  Installer), the identity names, the App Store Connect API key for notarization and the shared
  Sparkle EdDSA private key.
- The matching Sparkle public key, committed as `Sparkle/public_ed_key` (`generate_keys -p`
  prints it). It is the key installed apps trust: `build.sh` refuses a different
  `SPARKLE_PUBLIC_KEY` and `publish-release.sh` refuses a package whose app carries another
  key, so a key change shows up as a diff to that file. Until it is committed, the `release`
  environment's `SPARKLE_PUBLIC_KEY` variable takes its place. Never commit the private key.
- EasyKit must be public so SwiftPM resolves it in CI.
- A Developer ID Installer certificate (developer.apple.com → Certificates). Unlike the other
  Easy apps, EasyVirtualAudio ships a .pkg, so export both Developer ID certificates into one
  .p12 for `APPLE_CERTIFICATE` and add `APPLE_INSTALLER_IDENTITY`.
- Private vulnerability reporting switched on (Settings → Security); `SECURITY.md` and the issue
  form link to it.
- The workflow runs on `macos-26` (GitHub's default Xcode there is 26.x). Development used
  Xcode 27; if the first run fails to compile, pin an Xcode with `xcode-select` or move to a
  newer image.

## Building locally

```sh
./build.sh --release                               # needs every identity and key below
./build.sh --release --unsigned-pkg --skip-notarize # rehearsal without the Installer cert or notary (output in release-rehearsal)
```

The .pkg and appcast.xml are replaced as a pair. If a build stops between the two, `RELEASE_DIR/.replacing` is left behind: `publish-release.sh` refuses to publish, and the next `./build.sh --release` restores the previous pair before it writes anything new there. Only one build runs per release folder and per `BUILD` folder at a time (kernel locks on `RELEASE_DIR/.build-lock` and `BUILD/.release-lock`, released when the build ends); a second one stops at once. A release and a rehearsal share `BUILD` by default, so run them one after the other or give one its own `BUILD`. The package is assembled in `RELEASE_DIR/.pkg-work`, so builds into different folders never share files. `publish-release.sh` checks and uploads its own copies of the two files.

`build.sh --help` lists the environment: `DEVELOPER_ID_APPLICATION`, `DEVELOPER_ID_INSTALLER`,
`SPARKLE_PUBLIC_KEY`, `SPARKLE_PRIVATE_KEY_FILE`, `SPARKLE_BIN` (a folder with `sign_update`; by
default the one in the Sparkle package SwiftPM resolved for EasyKit, so it matches the embedded
framework), and `NOTARY_PROFILE` or `NOTARY_KEY_PATH`/`NOTARY_KEY_ID`/`NOTARY_ISSUER`.
Output goes to `~/Library/Caches/EasyVirtualAudio/release`. `scripts/publish-release.sh --dry-run`
shows what would be uploaded.

Sparkle.framework comes from EasyKit's EasyUpdater: `make` embeds and signs it with EasyKit's
`Scripts/embed-sparkle.sh`, and `build.sh` checks each of its parts for the Developer ID, the
hardened runtime and a timestamp.

Status for 1.0.0: signing (Sparkle included), packaging and the appcast were rehearsed locally with throwaway keys;
notarization, the Installer signature and the workflow itself have not run yet.

## Updates and the driver

Sparkle installs the `.pkg` (`sparkle:installationType="package"`). The package's postinstall
script swaps the driver atomically (`scripts/driver-swap.sh`: lock, backup, journal, recovery)
and restarts `coreaudiod`.
