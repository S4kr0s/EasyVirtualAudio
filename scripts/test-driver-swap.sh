#!/bin/sh
# Exercises scripts/driver-swap.sh against a temporary HAL folder (no root, no coreaudiod restart).
set -eu

NEW="${1:?usage: test-driver-swap.sh /path/to/EasyVirtualAudio.driver}"
SWAP="$(cd "$(dirname "$0")" && pwd)/driver-swap.sh"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/eva swap test.XXXXXX")
trap 'chflags -R nouchg "$TMP" 2>/dev/null; rm -rf "$TMP"' EXIT

export EVA_HAL_DIR="$TMP/HAL" EVA_STATE_DIR="$TMP/State" EVA_ALLOW_NONROOT=1 EVA_SKIP_RESTART=1
HAL="$EVA_HAL_DIR" failures=0
pass() { echo "ok   $*"; }
fail() { echo "FAIL $*"; failures=$((failures + 1)); }

OLD="$TMP/old/EasyVirtualAudio.driver" LEGACY="$TMP/old/DiscordAudioFix.driver"
mkdir -p "$TMP/old"
ditto "$NEW" "$OLD"; mkdir -p "$OLD/Contents/Resources"; echo old > "$OLD/Contents/Resources/marker"
codesign --force --sign - --timestamp=none "$OLD" 2>/dev/null
ditto "$OLD" "$LEGACY"

reset() {
    rm -rf "$HAL" "$EVA_STATE_DIR"; mkdir -p "$HAL"
    [ "${1:-}" = old ] && ditto "$OLD" "$HAL/EasyVirtualAudio.driver" || true
    [ "${1:-}" = legacy ] && ditto "$LEGACY" "$HAL/DiscordAudioFix.driver" || true
}
same() { diff -r "$1" "$2" >/dev/null 2>&1; }
clean_state() { [ ! -e "$EVA_STATE_DIR/driver-backup" ] && [ ! -e "$EVA_STATE_DIR/driver-swap.lock" ] && [ ! -L "$EVA_STATE_DIR/driver-swap.lock" ] && [ ! -e "$EVA_STATE_DIR/driver-swap.op" ] && [ ! -e "$EVA_STATE_DIR/restart-pending" ]; }

reset old
if sh "$SWAP" install "$NEW" >/dev/null 2>&1 && same "$NEW" "$HAL/EasyVirtualAudio.driver" && clean_state
then pass "install replaces the old driver"; else fail "install replaces the old driver"; fi

reset legacy
if sh "$SWAP" install "$NEW" >/dev/null 2>&1 && [ ! -e "$HAL/DiscordAudioFix.driver" ] && same "$NEW" "$HAL/EasyVirtualAudio.driver"
then pass "install removes the legacy DiscordAudioFix.driver"; else fail "legacy upgrade"; fi

for point in after-move after-place; do
    reset old
    if ! EVA_FAULT=$point sh "$SWAP" install "$NEW" >/dev/null 2>&1 && same "$OLD" "$HAL/EasyVirtualAudio.driver" && clean_state
    then pass "fault $point restores the old driver"; else fail "fault $point restore"; fi
done

reset old
if ! EVA_FAULT=backup-EasyVirtualAudio.driver sh "$SWAP" install "$NEW" >/dev/null 2>&1 && same "$OLD" "$HAL/EasyVirtualAudio.driver" && clean_state
then pass "failed backup move keeps the installed driver"; else fail "failed backup move deleted the driver"; fi
reset old; ditto "$LEGACY" "$HAL/DiscordAudioFix.driver"
if ! EVA_FAULT=backup-DiscordAudioFix.driver sh "$SWAP" install "$NEW" >/dev/null 2>&1 && same "$OLD" "$HAL/EasyVirtualAudio.driver" && same "$LEGACY" "$HAL/DiscordAudioFix.driver" && clean_state
then pass "failed legacy backup move restores both bundles"; else fail "failed legacy backup move"; fi

reset
if ! EVA_FAULT=after-place sh "$SWAP" install "$NEW" >/dev/null 2>&1 && [ ! -e "$HAL/EasyVirtualAudio.driver" ] && clean_state
then pass "failed fresh install leaves nothing behind"; else fail "failed fresh install"; fi

reset legacy
EVA_FAULT=kill-after-move sh "$SWAP" install "$NEW" >/dev/null 2>&1 || true
if [ -d "$EVA_STATE_DIR/driver-backup" ] && [ ! -e "$HAL/DiscordAudioFix.driver" ]
then pass "kill after move leaves the backup (only working copy) outside HAL"; else fail "kill after move state"; fi
if sh "$SWAP" install "$NEW" >/dev/null 2>&1 && same "$NEW" "$HAL/EasyVirtualAudio.driver" && [ ! -e "$HAL/DiscordAudioFix.driver" ] && clean_state
then pass "retry after a kill recovers and installs"; else fail "retry after kill"; fi

reset legacy
EVA_FAULT=kill-after-move sh "$SWAP" install "$NEW" >/dev/null 2>&1 || true
if ! sh "$SWAP" install "$TMP/missing/EasyVirtualAudio.driver" >/dev/null 2>&1 && same "$LEGACY" "$HAL/DiscordAudioFix.driver" && clean_state
then pass "retry with an invalid source still recovers the old driver"; else fail "invalid source left the driver outside HAL"; fi

reset old; ditto "$LEGACY" "$HAL/DiscordAudioFix.driver"
EVA_FAULT="after-place kill-restore-DiscordAudioFix.driver" sh "$SWAP" install "$NEW" >/dev/null 2>&1 || true
if ! sh "$SWAP" install "$TMP/missing/EasyVirtualAudio.driver" >/dev/null 2>&1 && same "$OLD" "$HAL/EasyVirtualAudio.driver" && same "$LEGACY" "$HAL/DiscordAudioFix.driver" && clean_state
then pass "interrupted rollback is finished by the next run"; else fail "interrupted rollback discarded the legacy original"; fi

reset old; ditto "$LEGACY" "$HAL/DiscordAudioFix.driver"
EVA_FAULT="after-place journal-restoring restore-DiscordAudioFix.driver" sh "$SWAP" install "$NEW" >/dev/null 2>&1 || true
if ! sh "$SWAP" install "$TMP/missing/EasyVirtualAudio.driver" >/dev/null 2>&1 && same "$OLD" "$HAL/EasyVirtualAudio.driver" && same "$LEGACY" "$HAL/DiscordAudioFix.driver" && clean_state
then pass "a rollback that could not record its state is redone"; else fail "recovery discarded the original legacy driver"; fi

reset old
EVA_FAULT=kill-after-move sh "$SWAP" uninstall >/dev/null 2>&1 || true
if sh "$SWAP" install "$NEW" >/dev/null 2>&1 && same "$NEW" "$HAL/EasyVirtualAudio.driver" && clean_state
then pass "install after a killed uninstall"; else fail "install after killed uninstall"; fi

reset old
EVA_FAULT=kill-discard sh "$SWAP" uninstall >/dev/null 2>&1 || true
if ! sh "$SWAP" install "$TMP/missing/EasyVirtualAudio.driver" >/dev/null 2>&1 && [ ! -e "$HAL/EasyVirtualAudio.driver" ] && clean_state
then pass "uninstall killed while discarding is finished, not rolled back"; else fail "killed discard put the deleted driver back"; fi

reset legacy
if EVA_FAULT=discard sh "$SWAP" install "$NEW" >/dev/null 2>&1 && same "$NEW" "$HAL/EasyVirtualAudio.driver" && [ ! -e "$HAL/DiscordAudioFix.driver" ] \
    && sh "$SWAP" install "$NEW" >/dev/null 2>&1 && [ ! -e "$HAL/DiscordAudioFix.driver" ] && clean_state
then pass "failed backup cleanup keeps the finished install"; else fail "failed backup cleanup rolled the install back"; fi

reset legacy
EVA_FAULT=kill-journal-discarding sh "$SWAP" install "$NEW" >/dev/null 2>&1 || true
if ! sh "$SWAP" install "$TMP/missing/EasyVirtualAudio.driver" >/dev/null 2>&1 && same "$NEW" "$HAL/EasyVirtualAudio.driver" && [ ! -e "$HAL/DiscordAudioFix.driver" ] && clean_state && [ ! -e "$EVA_STATE_DIR/driver-swap.op.tmp" ]
then pass "kill during the journal write keeps the new driver alone"; else fail "kill during the journal write restored the legacy driver"; fi

reset old
if ! EVA_FAULT="journal-discarding discard" sh "$SWAP" uninstall >/dev/null 2>&1 && same "$OLD" "$HAL/EasyVirtualAudio.driver" \
    && ! sh "$SWAP" install "$TMP/missing/EasyVirtualAudio.driver" >/dev/null 2>&1 && same "$OLD" "$HAL/EasyVirtualAudio.driver" && clean_state
then pass "an uncommitted uninstall reports failure and keeps the driver"; else fail "uninstall reported success but the retry put the driver back"; fi

reset old; chflags uchg "$HAL/EasyVirtualAudio.driver/Contents/Info.plist"
if sh "$SWAP" uninstall >/dev/null 2>&1; then r1=0; else r1=1; fi
sh "$SWAP" install "$TMP/missing/EasyVirtualAudio.driver" >/dev/null 2>&1 || true
gone1=0; [ -e "$HAL/EasyVirtualAudio.driver" ] || gone1=1
chflags -R nouchg "$EVA_STATE_DIR" "$HAL" 2>/dev/null
if [ "$r1" = 0 ] && [ "$gone1" = 1 ] && ! sh "$SWAP" install "$TMP/missing/EasyVirtualAudio.driver" >/dev/null 2>&1 && [ ! -e "$HAL/EasyVirtualAudio.driver" ] && clean_state
then pass "an undeletable backup never brings an uninstalled driver back"; else fail "retry restored a successfully uninstalled driver"; fi

reset legacy; EVA_FAULT=kill-journal-discarding sh "$SWAP" install "$NEW" >/dev/null 2>&1 || true; rm -f "$TMP/restarts"
if ! EVA_RESTART_LOG="$TMP/restarts" EVA_FAULT=after-move sh "$SWAP" install "$NEW" >/dev/null 2>&1 && same "$NEW" "$HAL/EasyVirtualAudio.driver" && [ -s "$TMP/restarts" ] && clean_state
then pass "a rollback after recovery still restarts coreaudiod"; else fail "coreaudiod kept serving the old driver"; fi

reset old; EVA_FAULT=kill-restart sh "$SWAP" install "$NEW" >/dev/null 2>&1 || true; rm -f "$TMP/restarts"
if ! EVA_RESTART_LOG="$TMP/restarts" sh "$SWAP" install "$TMP/missing/EasyVirtualAudio.driver" >/dev/null 2>&1 && same "$NEW" "$HAL/EasyVirtualAudio.driver" && [ -s "$TMP/restarts" ] && clean_state
then pass "a restart lost to a kill is made by the next run"; else fail "a kill before the restart left coreaudiod on the old driver"; fi

for op in install uninstall; do
    reset old; rm -f "$TMP/restarts"
    if [ "$op" = install ]; then set -- install "$NEW"; else set -- uninstall; fi
    if ! EVA_RESTART_LOG="$TMP/restarts" EVA_FAULT="journal-$op" sh "$SWAP" "$@" >/dev/null 2>&1 && same "$OLD" "$HAL/EasyVirtualAudio.driver" && [ ! -e "$TMP/restarts" ] && clean_state && [ -z "$(ls -A "$EVA_STATE_DIR" 2>/dev/null | grep -vx driver-swap.flock)" ]
    then pass "a failed first journal write ($op) changes nothing"; else fail "a failed first journal write ($op)"; fi
done; set --

for op in install uninstall; do
    reset old
    if [ "$op" = install ]; then set -- install "$NEW"; else set -- uninstall; fi
    if ! EVA_FAULT=term-after-move sh "$SWAP" "$@" >/dev/null 2>&1 && same "$OLD" "$HAL/EasyVirtualAudio.driver" && clean_state
    then pass "TERM during $op rolls back before exiting"; else fail "TERM during $op"; fi
done; set --

reset old
if out=$(EVA_FAULT=term-after-place sh "$SWAP" install "$NEW" 2>/dev/null) && [ "$out" = "installed $HAL/EasyVirtualAudio.driver" ] && same "$NEW" "$HAL/EasyVirtualAudio.driver" && clean_state
then pass "TERM after placing the new driver reports the finished install"; else fail "TERM after placing ($out)"; fi

mkdir -p "$TMP/shim"
printf '#!/bin/sh\nexit 1\n' > "$TMP/shim/killall"; printf '#!/bin/sh\nexit 0\n' > "$TMP/shim/pgrep"
chmod +x "$TMP/shim/killall" "$TMP/shim/pgrep"
for op in install uninstall; do
    reset old
    if [ "$op" = install ]; then set -- install "$NEW"; else set -- uninstall; fi
    if ! PATH="$TMP/shim:$PATH" EVA_SKIP_RESTART=0 sh "$SWAP" "$@" >/dev/null 2>&1 && same "$OLD" "$HAL/EasyVirtualAudio.driver" && [ -e "$EVA_STATE_DIR/restart-pending" ] && [ ! -L "$EVA_STATE_DIR/driver-swap.lock" ] && [ ! -e "$EVA_STATE_DIR/driver-backup" ]
    then pass "a failed coreaudiod restart fails the $op, keeps the driver and stays pending"; else fail "failed coreaudiod restart ($op)"; fi
    rm -f "$EVA_STATE_DIR/restart-pending"
done; set --

reset old; EVA_FAULT=kill-restart sh "$SWAP" install "$NEW" >/dev/null 2>&1 || true
mkdir -p "$TMP/bad2/EasyVirtualAudio.driver/Contents/MacOS"
if ! PATH="$TMP/shim:$PATH" EVA_SKIP_RESTART=0 sh "$SWAP" install "$TMP/bad2/EasyVirtualAudio.driver" >/dev/null 2>&1 && same "$OLD" "$HAL/EasyVirtualAudio.driver" && [ -e "$EVA_STATE_DIR/restart-pending" ] && [ ! -e "$EVA_STATE_DIR/driver-backup" ] && [ ! -e "$EVA_STATE_DIR/driver-swap.op" ]
then pass "recovery keeps the backup until coreaudiod restarts"; else fail "recovery deleted backup before failed restart"; fi
rm -f "$EVA_STATE_DIR/restart-pending"

reset legacy; EVA_FAULT=kill-restart sh "$SWAP" install "$NEW" >/dev/null 2>&1 || true
mkdir -p "$TMP/bad3/EasyVirtualAudio.driver/Contents/MacOS"
EVA_FAULT=discard sh "$SWAP" install "$TMP/bad3/EasyVirtualAudio.driver" >/dev/null 2>&1 || true
if ! sh "$SWAP" install "$TMP/bad3/EasyVirtualAudio.driver" >/dev/null 2>&1 && [ ! -e "$HAL/DiscordAudioFix.driver" ] && same "$NEW" "$HAL/EasyVirtualAudio.driver" && clean_state
then pass "a backup left by a failed cleanup keeps its journal and is discarded"; else fail "backup without journal restored"; fi

mkdir -p "$TMP/pkgshim"
cat > "$TMP/pkgshim/pkgutil" <<SHIM
#!/bin/sh
if /usr/bin/perl -MFcntl=:flock -e 'open(my \$fh, ">>", shift) or exit 2; flock(\$fh, LOCK_EX | LOCK_NB) or exit 1' "\$EVA_STATE_DIR/driver-swap.flock"
then echo "\$* unlocked" >> "$TMP/pkgutil.log"; else echo "\$* locked" >> "$TMP/pkgutil.log"; fi
SHIM
chmod +x "$TMP/pkgshim/pkgutil"
reset old; rm -f "$TMP/pkgutil.log"
if PATH="$TMP/pkgshim:$PATH" sh "$(dirname "$SWAP")/uninstall-driver.sh" >/dev/null 2>&1 && [ "$(cat "$TMP/pkgutil.log" 2>/dev/null)" = "--forget de.sakros.EasyVirtualAudio.driver locked" ] && clean_state
then pass "uninstall forgets the receipt under the swap lock"; else fail "receipt outside lock"; fi

for fault in term-journal-committed term-discard term-after-commit; do
    for op in install uninstall; do
        reset old; rm -f "$TMP/pkgutil.log" "$TMP/restarts-6r"
        if [ "$op" = install ]; then set -- install "$NEW"; want="installed"; receipt=""
        else set -- uninstall; want="removed"; receipt="--forget de.sakros.EasyVirtualAudio.driver locked"; fi
        if out=$(PATH="$TMP/pkgshim:$PATH" EVA_FAULT=$fault EVA_RESTART_LOG="$TMP/restarts-6r" sh "$SWAP" "$@" 2>/dev/null) \
            && [ "$out" = "$want $HAL/EasyVirtualAudio.driver" ] && clean_state && [ "$(wc -l < "$TMP/restarts-6r" | tr -d ' ')" = 1 ] \
            && [ "$(cat "$TMP/pkgutil.log" 2>/dev/null)" = "$receipt" ] \
            && if [ "$op" = install ]; then same "$NEW" "$HAL/EasyVirtualAudio.driver"; else [ ! -e "$HAL/EasyVirtualAudio.driver" ]; fi
        then pass "$fault during $op reports the finished $op"; else fail "$fault during $op"; fi
    done
done; set --

reset; ln -s ../Gone/DiscordAudioFix.driver "$HAL/DiscordAudioFix.driver"
if sh "$SWAP" uninstall >/dev/null 2>&1 && [ ! -L "$HAL/DiscordAudioFix.driver" ] && clean_state
then pass "uninstall removes a dangling legacy driver link"; else fail "dangling legacy link"; fi

reset; mkdir -p "$TMP/Elsewhere"; rm -rf "$TMP/Elsewhere/DiscordAudioFix.driver"; ditto "$LEGACY" "$TMP/Elsewhere/DiscordAudioFix.driver"
ln -s ../Elsewhere/DiscordAudioFix.driver "$HAL/DiscordAudioFix.driver"
if ! EVA_FAULT=after-move sh "$SWAP" install "$NEW" >/dev/null 2>&1 && [ "$(readlink "$HAL/DiscordAudioFix.driver")" = ../Elsewhere/DiscordAudioFix.driver ] && same "$LEGACY" "$HAL/DiscordAudioFix.driver" && clean_state
then pass "a rollback restores a relative symlinked legacy driver"; else fail "relative symlink rollback"; fi

reset old
EVA_HOLD_LOCK=2 sh "$SWAP" install "$NEW" >"$TMP/a.log" 2>&1 & a=$!; sleep 0.5
sh "$SWAP" uninstall >"$TMP/b.log" 2>&1 & b=$!
rc_tmp=0; wait $a || rc_tmp=$?; ra=$rc_tmp; rc_tmp=0; wait $b || rc_tmp=$?; rb=$rc_tmp
if [ $ra -eq 0 ] && [ $rb -eq 0 ] && [ ! -e "$HAL/EasyVirtualAudio.driver" ] && clean_state
then pass "overlapping install + uninstall run one after the other"; else fail "overlap ($ra, $rb)"; fi

reset old; mkdir -p "$EVA_STATE_DIR/driver-swap.lock"; ln -s 999999 "$EVA_STATE_DIR/driver-swap.takeover"
if sh "$SWAP" install "$NEW" >/dev/null 2>&1 && same "$NEW" "$HAL/EasyVirtualAudio.driver" && clean_state && [ ! -e "$EVA_STATE_DIR/driver-swap.lock" ] && [ ! -L "$EVA_STATE_DIR/driver-swap.takeover" ]
then pass "pre-release lock leftovers are cleared"; else fail "pre-release lock leftover"; fi

reset old; mkdir -p "$EVA_STATE_DIR"; ln -s 999999 "$EVA_STATE_DIR/driver-swap.lock"; ln -s 999998 "$EVA_STATE_DIR/driver-swap.takeover"
: > "$TMP/cs.log"
EVA_CS_LOG="$TMP/cs.log" EVA_HOLD_LOCK=12 sh "$SWAP" install "$NEW" >"$TMP/c0.log" 2>&1 & pids="$!"; sleep 1
for i in 1 2 3 4; do EVA_CS_LOG="$TMP/cs.log" EVA_HOLD_LOCK=1 sh "$SWAP" install "$NEW" >"$TMP/c$i.log" 2>&1 & pids="$pids $!"; done
rcs=""; for p in $pids; do rc_tmp=0; wait "$p" || rc_tmp=$?; rcs="$rcs$rc_tmp"; done
serial=$(awk '$1 == "in" { if (open != "") bad = 1; open = $2; n++ } $1 == "out" { if (open != $2) bad = 1; open = "" } END { print (bad || open != "" ? "no" : n) }' "$TMP/cs.log")
if [ "$rcs" = 00000 ] && [ "$serial" = 5 ] && same "$NEW" "$HAL/EasyVirtualAudio.driver" && clean_state
then pass "overlapping runs enter the critical section one at a time"; else fail "runs overlapped ($rcs)"; fi

reset old; EVA_FAULT=kill-after-move sh "$SWAP" install "$NEW" >/dev/null 2>&1 || true; start=$(date +%s)
if sh "$SWAP" install "$NEW" >/dev/null 2>&1 && [ $(( $(date +%s) - start )) -lt 5 ] && same "$NEW" "$HAL/EasyVirtualAudio.driver" && clean_state
then pass "a killed run's lock is released with it"; else fail "killed run's lock held"; fi

reset legacy; ditto "$OLD" "$HAL/EasyVirtualAudio.driver"
if sh "$SWAP" uninstall >/dev/null 2>&1 && [ -z "$(ls "$HAL")" ] && clean_state
then pass "uninstall removes new and legacy bundles"; else fail "uninstall"; fi

reset old; mkdir -p "$TMP/bad/EasyVirtualAudio.driver/Contents/MacOS"
if ! sh "$SWAP" install "$TMP/bad/EasyVirtualAudio.driver" >/dev/null 2>&1 && same "$OLD" "$HAL/EasyVirtualAudio.driver"
then pass "invalid source refused"; else fail "invalid source"; fi

[ $failures -eq 0 ] && echo "driver-swap: all checks passed" || { echo "driver-swap: $failures failed"; exit 1; }
