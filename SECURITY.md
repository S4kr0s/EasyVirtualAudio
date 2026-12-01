# Security

## Supported versions

Only the latest release gets fixes.

## Reporting a vulnerability

Please report security problems privately through GitHub's
[private vulnerability reporting](https://github.com/S4kr0s/EasyVirtualAudio/security/advisories/new),
not in a public issue. Include the macOS version, the EasyVirtualAudio version and the steps to
reproduce.

## Scope

EasyVirtualAudio installs a Core Audio driver that runs inside `coreaudiod`, and the app asks for
your administrator password to install or remove it. Issues in the driver, the install and
uninstall scripts, the shared-memory channel between app and driver, and the update path
(installer package and Sparkle appcast) are all in scope.
