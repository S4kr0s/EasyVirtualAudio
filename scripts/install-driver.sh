#!/bin/sh
# Installs the EasyVirtualAudio HAL driver and restarts coreaudiod. Must run as root.
#   install-driver.sh /path/to/EasyVirtualAudio.driver
# The replacement itself (backup, verify, restore on failure) lives in driver-swap.sh.
set -eu
exec /bin/sh "$(dirname "$0")/driver-swap.sh" install "${1:?usage: install-driver.sh /path/to/EasyVirtualAudio.driver}"
