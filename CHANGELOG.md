# Changelog

All notable changes to EasyVirtualAudio. Versions follow [Semantic Versioning](https://semver.org).

## [1.0.0]

First public release, free and open source under the GPL-3.0.

- **New name.** DiscordAudioFix is now EasyVirtualAudio (`de.sakros.EasyVirtualAudio`). Your
  settings, virtual mics and routing are copied over on first launch.
- **Installer package.** One signed `.pkg` installs the app and the driver. Later updates arrive
  through the app.
- **The driver** is now `EasyVirtualAudio.driver` and replaces `DiscordAudioFix.driver`. It keeps
  the device UIDs, so Discord and other apps keep the selected input. Driver installs are atomic:
  the previous driver is backed up and restored if anything fails.
- **New mics** are called "Virtual Mic N".
- **German** user interface.
- **In-app updates** through Sparkle (Settings → Updates), plus an About window and "Copy
  Diagnostics" for bug reports.
- **After upgrading from DiscordAudioFix:** allow microphone access again when macOS asks, and
  switch "Launch at login" back on in Settings (the new app identity cannot take over either).
