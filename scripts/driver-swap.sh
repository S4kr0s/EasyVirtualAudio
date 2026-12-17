#!/bin/sh
# Transactional install/uninstall of the EasyVirtualAudio HAL driver (root required).
#   driver-swap.sh install /path/to/EasyVirtualAudio.driver | uninstall
set -eu

HAL="${EVA_HAL_DIR:-/Library/Audio/Plug-Ins/HAL}"
STATE="${EVA_STATE_DIR:-/Library/Application Support/EasyVirtualAudio}"
NAME="EasyVirtualAudio.driver" EXE="EasyVirtualAudio" LEGACY="DiscordAudioFix.driver"
BACKUP="$STATE/driver-backup" INCOMING="$STATE/driver-incoming"
LOCK="$STATE/driver-swap.flock" JOURNAL="$STATE/driver-swap.op" PENDING="$STATE/restart-pending"
hal_changed=0 reloaded=0 started=0 committed=0

say() { echo "driver-swap: $*" >&2; }
die() { say "$*"; exit 1; }
valid_driver() { [ -x "$1/Contents/MacOS/$EXE" ] && codesign --verify --strict "$1" 2>/dev/null; }
journal_state() { cat "$JOURNAL" 2>/dev/null || true; }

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

try_lock() {
    /usr/bin/perl -MFcntl=:flock -e 'open(my $fh, ">&=", 9) or exit 2; flock($fh, LOCK_EX | LOCK_NB) or exit 1'
}

acquire_lock() {
    exec 9>>"$LOCK" || die "could not open the lock file $LOCK"
    waited=0
    while ! try_lock; do
        [ "$waited" -ge 120 ] && die "another driver install or uninstall is still running"
        sleep 1; waited=$((waited + 1))
    done
    trap finish EXIT
    trap on_signal INT TERM HUP
    rm -rf "$STATE/driver-swap.lock" "$STATE/driver-swap.takeover"
}

report_success() {
    if [ "$action" = install ]; then
        echo "installed $HAL/$NAME"
    else
        pkgutil --forget de.sakros.EasyVirtualAudio.driver >/dev/null 2>&1 || true
        echo "removed $HAL/$NAME"
    fi
}

on_signal() {
    trap '' INT TERM HUP
    say "interrupted; recovering the driver folder before exiting"
    recover
    if [ "$started" = 1 ] && [ "$committed" = 1 ] && [ ! -d "$BACKUP" ] && [ ! -f "$JOURNAL" ]; then
        report_success; exit 0
    fi
    exit 1
}

write_journal() {
    printf '%s\n' "$1" > "$JOURNAL.tmp" && fault "journal-$1" && mv -f "$JOURNAL.tmp" "$JOURNAL" \
        || { rm -f "$JOURNAL.tmp"; return 1; }
    hal_changed=1 reloaded=0
    [ -e "$PENDING" ] || : > "$PENDING"
}

restore_backup() {
    [ -d "$BACKUP" ] || [ -f "$JOURNAL" ] || return 0
    [ "$(journal_state)" = install-placing ] && rm -rf "$HAL/$NAME"
    write_journal restoring || { say "could not record the rollback; the next run retries it"; return 1; }
    for base in "$NAME" "$LEGACY"; do
        bundle="$BACKUP/$base"
        [ -e "$bundle" ] || [ -L "$bundle" ] || continue
        fault "restore-$base" || return 1
        rm -rf "$HAL/$base"
        mv "$bundle" "$HAL/$base"
        say "restored $HAL/$base"
    done
    rm -rf "$BACKUP"
    rm -f "$JOURNAL"
}

discard_backup() {
    write_journal discarding || { say "could not record the finished operation"; return 1; }
    fault journal-committed || true
    committed=1 reloaded=1
    fault discard || return 0
    rm -rf "$BACKUP" || { say "could not delete the backup; the next run retries"; return 0; }
    rm -f "$JOURNAL"
    fault after-commit || true
}

restart_coreaudiod() {
    if [ "${EVA_SKIP_RESTART:-0}" = 1 ]; then
        [ -n "${EVA_RESTART_LOG:-}" ] && echo restart >> "$EVA_RESTART_LOG"
        return 0
    fi
    killall coreaudiod 2>/dev/null && return 0
    pgrep -x coreaudiod >/dev/null 2>&1 && return 1 || return 0
}

reload_and_commit() {
    fault restart || return 1
    restart_coreaudiod || { say "could not restart coreaudiod"; return 1; }
    discard_backup || return 1
}

recover() {
    rm -rf "$INCOMING" "$JOURNAL.tmp"
    [ -d "$BACKUP" ] || [ -f "$JOURNAL" ] || return 0
    st=$(journal_state)
    if [ "$st" = discarding ]; then
        say "finishing an interrupted cleanup"
        rm -rf "$BACKUP" || die "could not delete the old backup in $STATE; the driver is unchanged"
        committed=1
        [ "$started" = 1 ] && reloaded=1
    elif [ "$st" = install-placing ] && valid_driver "$HAL/$NAME"; then
        say "finishing an interrupted install"
        if reload_and_commit; then committed=1
        else say "could not restart coreaudiod; putting the previous driver back"; restore_backup; fi
    else
        say "rolling back an interrupted install or uninstall"
        restore_backup
    fi
    [ -d "$BACKUP" ] || rm -f "$JOURNAL"
}

backup_installed() {
    write_journal "$1" || return 1
    mkdir -p "$BACKUP" || return 1
    for base in "$NAME" "$LEGACY"; do
        if [ -e "$HAL/$base" ] || [ -L "$HAL/$base" ]; then
            fault "backup-$base" || return 1
            mv "$HAL/$base" "$BACKUP/$base" || return 1
        fi
    done
}

do_install() {
    rm -rf "$INCOMING"; mkdir -p "$INCOMING" || return 1
    ditto --noextattr --noqtn "$1" "$INCOMING/$NAME" || return 1
    [ "$(id -u)" -eq 0 ] && { chown -R root:wheel "$INCOMING/$NAME" || return 1; }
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

finish() {
    st=$(journal_state)
    if [ -n "$st" ] && [ "$st" != discarding ]; then
        say "an unfinished operation remains; the next run completes it and restarts coreaudiod"
    elif [ "$hal_changed" = 1 ] && [ "${reloaded:-0}" = 1 ]; then
        rm -f "$PENDING"
    elif [ "$hal_changed" = 1 ]; then
        fault restart || true
        if restart_coreaudiod; then
            rm -f "$PENDING"
        else
            say "could not restart coreaudiod; the new driver loads after a restart or reboot"
            [ -z "${EVA_CS_LOG:-}" ] || echo "out $$" >> "$EVA_CS_LOG"
            exit 1
        fi
    fi
    [ -z "${EVA_CS_LOG:-}" ] || echo "out $$" >> "$EVA_CS_LOG"
}

[ "$(id -u)" -eq 0 ] || [ "${EVA_ALLOW_NONROOT:-0}" = 1 ] || die "must run as root"
action="${1:-}"
case "$action" in
    install) src="${2:-}"; [ -n "$src" ] || die "usage: driver-swap.sh install /path/to/$NAME" ;;
    uninstall) ;;
    *) die "usage: driver-swap.sh install /path/to/$NAME | uninstall" ;;
esac

mkdir -p "$HAL" "$STATE"
acquire_lock
[ -z "${EVA_CS_LOG:-}" ] || echo "in $$" >> "$EVA_CS_LOG"
if [ -d "$BACKUP" ] || [ -f "$JOURNAL" ] || [ -e "$PENDING" ]; then hal_changed=1; fi
recover
if [ -d "$BACKUP" ] || [ -f "$JOURNAL" ]; then
    die "an interrupted operation could not be finished; nothing was changed, try again"
fi
if [ "$action" = install ] && ! valid_driver "$src"; then
    die "not a valid, signed $NAME bundle: $src"
fi

committed=0 started=1
if [ "$action" = install ]; then
    if do_install "$src"; then report_success
    else restore_backup; rm -rf "$INCOMING"; die "install failed; the previous driver was kept"; fi
else
    if do_uninstall; then report_success
    else restore_backup; die "uninstall failed; the driver was kept"; fi
fi
