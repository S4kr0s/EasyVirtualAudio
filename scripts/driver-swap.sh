#!/bin/sh
# Installs or removes the EasyVirtualAudio HAL driver without ever leaving the Mac without a
# working driver when something fails half-way. Must run as root.
#
#   driver-swap.sh install /path/to/EasyVirtualAudio.driver
#   driver-swap.sh uninstall
#
# How: one lock serializes every install and uninstall. The old bundle(s) move to a backup
# folder outside the HAL scan path, the new bundle moves in and is verified, and only then is
# the backup deleted. Any failure puts the backup back. A run that was killed half-way leaves
# its backup behind; the next run restores or discards it before doing anything else.
#
# Test overrides (scripts/test-driver-swap.sh): EVA_HAL_DIR, EVA_STATE_DIR, EVA_ALLOW_NONROOT=1,
# EVA_SKIP_RESTART=1, EVA_FAULT=<space-separated points: after-move, after-place,
# backup-<bundle name>, restore-<bundle name>; a kill- prefix kills the run there>,
# EVA_HOLD_LOCK=<seconds> (holding the lock with the old bundles moved out),
# EVA_CS_LOG=<file> (each run appends "in <pid>" once it holds the lock and "out <pid>" on exit).
set -eu

HAL="${EVA_HAL_DIR:-/Library/Audio/Plug-Ins/HAL}"
STATE="${EVA_STATE_DIR:-/Library/Application Support/EasyVirtualAudio}"
NAME="EasyVirtualAudio.driver"
EXE="EasyVirtualAudio"
LEGACY="DiscordAudioFix.driver" # the same driver under its pre-1.0 name
BACKUP="$STATE/driver-backup"
INCOMING="$STATE/driver-incoming"
LOCK="$STATE/driver-swap.flock"
JOURNAL="$STATE/driver-swap.op" # which operation the backup belongs to
# Exists from the first change to the HAL folder until coreaudiod has been restarted, so a
# restart lost to a kill is made by the next run.
PENDING="$STATE/restart-pending"
hal_changed=0
reloaded=0
# Set once this run's own operation starts, and when recovery commits it rather than undoing it.
started=0 committed=0

say() { echo "driver-swap: $*" >&2; }
die() { say "$*"; exit 1; }

valid_driver() {
    [ -x "$1/Contents/MacOS/$EXE" ] && codesign --verify --strict "$1" 2>/dev/null
}

# The lock is a kernel lock (flock) on LOCK, held through file descriptor 9 for the whole run.
# The kernel releases it when the run ends however it ends (a kill -9 or a power loss included),
# and never while the run is alive, however long it is paused. So there is no stale lock to
# judge and no way for two runs to hold it at once.
try_lock() {
    /usr/bin/perl -MFcntl=:flock -e 'open(my $fh, ">&=", 9) or exit 2; flock($fh, LOCK_EX | LOCK_NB) or exit 1'
}

acquire_lock() {
    exec 9>>"$LOCK" || die "could not open the lock file $LOCK"
    waited=0
    while ! try_lock; do
        [ "$waited" -ge 120 ] && die "another driver install or uninstall is still running"
        sleep 1
        waited=$((waited + 1))
    done
    trap finish EXIT
    trap on_signal INT TERM HUP
    # Pre-release builds locked with a symlink or a directory at these paths; they mean nothing now.
    rm -rf "$STATE/driver-swap.lock" "$STATE/driver-swap.takeover"
}

# INT, TERM or HUP: put the HAL folder back in a consistent state (the same recovery the next
# run would do) before exiting, so finish() never restarts coreaudiod on a half-done swap.
on_signal() {
    trap '' INT TERM HUP
    say "interrupted; recovering the driver folder before exiting"
    recover
    # Recovery may have finished this run's operation instead of undoing it (the new driver was
    # already in place, or only the backup's cleanup was left): then it succeeded, and saying
    # "the previous driver was kept" would be wrong.
    if [ "$started" = 1 ] && [ "$committed" = 1 ] && [ ! -d "$BACKUP" ] && [ ! -f "$JOURNAL" ]; then
        report_success
        exit 0
    fi
    exit 1
}

# The one way a run ends well, whether it finished normally or a signal's recovery finished it.
report_success() {
    if [ "$action" = install ]; then
        echo "installed $HAL/$NAME"
    else
        # The driver's installer receipt goes while the lock is still held: a .pkg install
        # waiting for the lock writes its own receipt after this.
        pkgutil --forget de.sakros.EasyVirtualAudio.driver >/dev/null 2>&1 || true
        echo "removed $HAL/$NAME"
    fi
}

# Puts the backed-up bundle(s) back. The journal says "install-placing" only once every old
# bundle has left the HAL folder; from then on a bundle there is the new one that failed, so it
# is removed first. Before that point ("install") a bundle there is still the original: keep it.
# The journal then says "restoring" until every bundle is back, so a rollback that is killed
# half-way is finished by the next run instead of being mistaken for a completed install.
restore_backup() {
    [ -d "$BACKUP" ] || [ -f "$JOURNAL" ] || return 0
    if [ "$(cat "$JOURNAL" 2>/dev/null || true)" = install-placing ]; then
        rm -rf "$HAL/$NAME"
    fi
    write_journal restoring || { say "could not record the rollback; the next run retries it"; return 1; }
    for base in "$NAME" "$LEGACY"; do
        bundle="$BACKUP/$base"
        # -L too: a relative symlink resolves in HAL but may dangle in the backup folder.
        [ -e "$bundle" ] || [ -L "$bundle" ] || continue
        fault "restore-$base" || return 1
        rm -rf "$HAL/$base"
        mv "$bundle" "$HAL/$base"
        say "restored $HAL/$base"
    done
    rm -rf "$BACKUP"
    rm -f "$JOURNAL"
}

# The journal is replaced in one rename, so a run killed while writing it leaves the previous
# state, never an empty file.
write_journal() {
    printf '%s\n' "$1" > "$JOURNAL.tmp" && fault "journal-$1" && mv -f "$JOURNAL.tmp" "$JOURNAL" \
        || { rm -f "$JOURNAL.tmp"; return 1; }
    # Every change to the HAL folder comes after a journal entry, so coreaudiod must reload from
    # here on, whatever happens next. (A kill before the marker exists leaves the journal, and
    # recovery counts that as a change too.)
    hal_changed=1
    reloaded=0
    [ -e "$PENDING" ] || : > "$PENDING"
}

# The operation is done: the backup goes. It is called only after coreaudiod has reloaded the
# folder, so "discarding" always means a loaded driver. Writing "discarding" is the commit point: it tells a
# later run that a half-deleted backup is not something to put back. If it can't be written the
# operation is not committed, so the caller rolls it back and reports the failure.
discard_backup() {
    write_journal discarding || { say "could not record the finished operation"; return 1; }
    fault journal-committed || true
    # The commit point: a signal from here on finishes this operation instead of undoing it.
    # coreaudiod has already loaded this folder, so finish() must not restart it again.
    committed=1 reloaded=1
    # The operation itself is done, so a failure here must not roll it back: the next run's
    # recover() finishes the cleanup.
    fault discard || return 0
    # A backup that won't go keeps "discarding", so no later run restores from it.
    rm -rf "$BACKUP" || { say "could not delete the backup; the next run retries"; return 0; }
    rm -f "$JOURNAL"
    fault after-commit || true
}

# A run that died half-way leaves its backup. Keep the new driver if it is in place and valid,
# otherwise go back to what was there before.
recover() {
    rm -rf "$INCOMING" "$JOURNAL.tmp"
    [ -d "$BACKUP" ] || [ -f "$JOURNAL" ] || return 0
    # Only after "install-placing" can a valid bundle in HAL be the new driver; in any other
    # state (still backing up, uninstalling, restoring) it is an original, so roll back.
    # "discarding" means the operation finished and only its backup was being deleted.
    if [ "$(cat "$JOURNAL" 2>/dev/null || true)" = discarding ]; then
        say "finishing an interrupted cleanup"
        rm -rf "$BACKUP" || die "could not delete the old backup in $STATE; the driver is unchanged"
        committed=1
        # This run wrote "discarding" itself (a signal stopped it): coreaudiod already loaded the
        # folder, so finish() must not restart it again. A later run restarts it as before.
        [ "$started" = 1 ] && reloaded=1
    elif [ "$(cat "$JOURNAL" 2>/dev/null || true)" = install-placing ] && valid_driver "$HAL/$NAME"; then
        # As in a normal install, the backup goes only once coreaudiod has reloaded the folder;
        # if it can't be restarted, the previous driver goes back.
        say "finishing an interrupted install"
        if reload_and_commit; then
            committed=1
        else
            say "could not restart coreaudiod; putting the previous driver back"
            restore_backup
        fi
    else
        say "rolling back an interrupted install or uninstall"
        restore_backup
    fi
    # A backup that is still there (its cleanup or restore failed) keeps its journal, so the
    # next run knows whether to discard it or put it back. A backup without a journal would be
    # put back, even next to a committed driver.
    [ -d "$BACKUP" ] || rm -f "$JOURNAL"
}

fault() {
    for point in ${EVA_FAULT:-}; do
        case "$point" in
            "$1") say "injected fault: $1"; return 1 ;;
            "kill-$1") say "injected kill: $1"; kill -9 $$ ;;
            "term-$1") say "injected TERM: $1"; kill -TERM $$ ;;
        esac
    done
    return 0
}

# Moves every installed copy (new and legacy name) into the backup folder.
backup_installed() {
    write_journal "$1" || return 1
    mkdir -p "$BACKUP" || return 1
    for base in "$NAME" "$LEGACY"; do
        # -L too: a symlinked driver whose target is gone must still leave the HAL folder.
        if [ -e "$HAL/$base" ] || [ -L "$HAL/$base" ]; then
            fault "backup-$base" || return 1
            mv "$HAL/$base" "$BACKUP/$base" || return 1
        fi
    done
}

do_install() {
    src="$1"
    rm -rf "$INCOMING"
    mkdir -p "$INCOMING" || return 1
    # Copy next to the HAL folder first (same volume), so moving it in is atomic.
    ditto --noextattr --noqtn "$src" "$INCOMING/$NAME" || return 1
    if [ "$(id -u)" -eq 0 ]; then
        chown -R root:wheel "$INCOMING/$NAME" || return 1
    fi
    find "$INCOMING/$NAME" -type d -exec chmod 755 {} + || return 1
    find "$INCOMING/$NAME" -type f -exec chmod 644 {} + || return 1
    chmod 755 "$INCOMING/$NAME/Contents/MacOS/$EXE" || return 1
    valid_driver "$INCOMING/$NAME" || { say "copied driver fails verification"; return 1; }

    backup_installed install || return 1
    write_journal install-placing || return 1
    fault after-move || return 1
    [ "${EVA_HOLD_LOCK:-0}" -gt 0 ] && sleep "$EVA_HOLD_LOCK"
    mv "$INCOMING/$NAME" "$HAL/$NAME" || return 1
    fault after-place || return 1
    valid_driver "$HAL/$NAME" || { say "installed driver fails verification"; return 1; }
    rm -rf "$INCOMING"
    reload_and_commit
}

do_uninstall() {
    backup_installed uninstall || return 1
    fault after-move || return 1
    [ "${EVA_HOLD_LOCK:-0}" -gt 0 ] && sleep "$EVA_HOLD_LOCK"
    reload_and_commit
}

# coreaudiod reloads the HAL folder while the backup still exists: if it can't be restarted the
# operation fails and the caller puts the previous driver back, so "the previous driver was
# kept" stays true. Only a reloaded folder is committed.
reload_and_commit() {
    fault restart || return 1
    restart_coreaudiod || { say "could not restart coreaudiod"; return 1; }
    # Commits and marks the folder as loaded (until the next journal entry changes it).
    discard_backup || return 1
}

restart_coreaudiod() {
    if [ "${EVA_SKIP_RESTART:-0}" = 1 ]; then
        if [ -n "${EVA_RESTART_LOG:-}" ]; then echo restart >> "$EVA_RESTART_LOG"; fi
        return 0
    fi
    # launchctl kickstart is refused for coreaudiod since macOS 14.4; launchd respawns it.
    # killall also fails when no coreaudiod runs (launchd starts a fresh one, which loads the
    # HAL folder as it is); it is a failure only if a daemon is still running.
    killall coreaudiod 2>/dev/null && return 0
    if pgrep -x coreaudiod >/dev/null 2>&1; then return 1; fi
    return 0
}

# The one exit point: if the HAL folder changed (or a killed run left a restart pending),
# coreaudiod restarts, whether this run succeeded, failed or rolled back.
finish() {
    # An operation that is neither finished nor rolled back (recovery itself failed) keeps the
    # restart pending: the next run recovers first and restarts coreaudiod then.
    state=$(cat "$JOURNAL" 2>/dev/null || true)
    if [ -n "$state" ] && [ "$state" != discarding ]; then
        say "an unfinished operation remains; the next run completes it and restarts coreaudiod"
    elif [ "$hal_changed" = 1 ] && [ "${reloaded:-0}" = 1 ]; then
        rm -f "$PENDING"
    elif [ "$hal_changed" = 1 ]; then
        fault restart || true
        if restart_coreaudiod; then
            rm -f "$PENDING"
        else
            # The marker stays, so the next run restarts it; this run reports the failure.
            say "could not restart coreaudiod; the new driver loads after a restart or reboot"
            [ -z "${EVA_CS_LOG:-}" ] || echo "out $$" >> "$EVA_CS_LOG"
            exit 1
        fi
    fi
    [ -z "${EVA_CS_LOG:-}" ] || echo "out $$" >> "$EVA_CS_LOG"
    # The lock goes with the process (file descriptor 9).
}

if [ "$(id -u)" -ne 0 ] && [ "${EVA_ALLOW_NONROOT:-0}" != 1 ]; then
    die "must run as root"
fi

action="${1:-}"
case "$action" in
    install)
        src="${2:-}"
        [ -n "$src" ] || die "usage: driver-swap.sh install /path/to/$NAME"
        ;;
    uninstall) ;;
    *) die "usage: driver-swap.sh install /path/to/$NAME | uninstall" ;;
esac

mkdir -p "$HAL" "$STATE"
acquire_lock
[ -z "${EVA_CS_LOG:-}" ] || echo "in $$" >> "$EVA_CS_LOG"
# Recovery comes before anything can fail, so an interrupted run is always repaired, even when
# this run then refuses its source.
if [ -d "$BACKUP" ] || [ -f "$JOURNAL" ]; then hal_changed=1; fi
if [ -e "$PENDING" ]; then hal_changed=1; fi
recover
# Nothing new starts on top of an operation recovery could not finish.
if [ -d "$BACKUP" ] || [ -f "$JOURNAL" ]; then
    die "an interrupted operation could not be finished; nothing was changed, try again"
fi

if [ "$action" = install ] && ! valid_driver "$src"; then
    die "not a valid, signed $NAME bundle: $src"
fi

# From here a signal's recovery may finish this run's own operation (see on_signal).
committed=0
started=1
if [ "$action" = install ]; then
    if do_install "$src"; then
        report_success
    else
        restore_backup
        rm -rf "$INCOMING"
        die "install failed; the previous driver was kept"
    fi
else
    if do_uninstall; then
        report_success
    else
        restore_backup
        die "uninstall failed; the driver was kept"
    fi
fi
