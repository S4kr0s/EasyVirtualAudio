#!/bin/sh
# Removes the EasyVirtualAudio HAL driver (and a pre-1.0 DiscordAudioFix.driver) and restarts
# coreaudiod. Must run as root. driver-swap.sh also forgets the driver's installer receipt
# (under its lock); the app's receipt stays until the app itself is deleted.
set -eu
exec /bin/sh "$(dirname "$0")/driver-swap.sh" uninstall
