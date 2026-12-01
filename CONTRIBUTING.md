# Contributing

Thanks for helping. Bug reports, fixes and translations are welcome.

## Building

You need an Apple Silicon Mac with macOS 15 or later and the Xcode command line tools.

```sh
make            # driver, app and eva-probe in ~/Library/Caches/EasyVirtualAudio/build
make test       # unit tests
```

Always build through `make`: the targets keep the build output outside the checkout. Installing the
driver (`make install-driver`) restarts the macOS audio service.

## Before you open a pull request

- `make`, `make test`, `make test-tsan`, `make driver-test` and `make swap-test` pass.
- New user-visible text is localized: run `make check-strings` and add the German entry to
  `App/Resources/de.lproj/Localizable.strings`.
- A SwiftUI display call in `App/UI` whose text is not a literal (`Text(title)`, `.help(name)`)
  gets a `// l10n: <where it is localized, or "user data">` comment on the line above.
  `make check-strings` requires it, so each String shown verbatim is a reviewed decision. A
  name that holds a bare word literal (`let title = "Retry"`) is flagged even with the comment.
- Code in the real-time path (the driver's I/O callbacks and the engine) does not allocate, lock
  or log.
- Keep the driver's bundle ID `local.discordaudiofix.driver`, the device UIDs and the shared-memory
  name: apps such as Discord store the selected input by UID, and coreaudiod keeps the driver's
  settings under its bundle ID. Visible names are EasyVirtualAudio.
- UI follows the "Mac Utility Line" design system (Panel surface, StatusChip, input meter strip).

## License

By contributing you agree that your contribution is licensed under the GPL-3.0 (see `LICENSE`).
