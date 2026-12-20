#!/bin/sh
# Exercises scripts/driver-swap.sh against a temporary HAL folder (no root, no coreaudiod restart).
set -eu
NEW="${1:?usage: test-driver-swap.sh /path/to/EasyVirtualAudio.driver}"
SWAP="$(cd "$(dirname "$0")" && pwd)/driver-swap.sh"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/eva swap test.XXXXXX")
trap 'chflags -R nouchg "$TMP" 2>/dev/null; rm -rf "$TMP"' EXIT

export EVA_HAL_DIR="$TMP/HAL" EVA_STATE_DIR="$TMP/State" EVA_ALLOW_NONROOT=1 EVA_SKIP_RESTART=1
HAL="$EVA_HAL_DIR" ST="$EVA_STATE_DIR" failures=0
CUR="$HAL/EasyVirtualAudio.driver" LEG="$HAL/DiscordAudioFix.driver" MISS="$TMP/missing/EasyVirtualAudio.driver"
OLD="$TMP/old/EasyVirtualAudio.driver" LEGACY="$TMP/old/DiscordAudioFix.driver"
mkdir -p "$TMP/old"; ditto "$NEW" "$OLD"; mkdir -p "$OLD/Contents/Resources"; echo old > "$OLD/Contents/Resources/marker"
codesign --force --sign - --timestamp=none "$OLD" 2>/dev/null; ditto "$OLD" "$LEGACY"

assert() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; failures=$((failures + 1)); fi; }
reset() {
    rm -rf "$HAL" "$ST"; mkdir -p "$HAL"
    case "${1:-}" in old) ditto "$OLD" "$CUR" ;; legacy) ditto "$LEGACY" "$LEG" ;; both) ditto "$OLD" "$CUR"; ditto "$LEGACY" "$LEG" ;; esac
}
same() { diff -r "$1" "$2" >/dev/null 2>&1; }
clean() { [ ! -e "$ST/driver-backup" ] && [ ! -e "$ST/driver-swap.lock" ] && [ ! -L "$ST/driver-swap.lock" ] && [ ! -e "$ST/driver-swap.op" ] && [ ! -e "$ST/restart-pending" ]; }
swap() { sh "$SWAP" "$@" >/dev/null 2>&1; }
fswap() { _f="$1"; shift; EVA_FAULT="$_f" sh "$SWAP" "$@" >/dev/null 2>&1; }
run_op() { if [ "$op" = install ]; then sh "$SWAP" install "$NEW"; else sh "$SWAP" uninstall; fi; }

reset old; assert "install replaces the old driver" 'swap install "$NEW" && same "$NEW" "$CUR" && clean'
reset legacy; assert "install removes the legacy DiscordAudioFix.driver" 'swap install "$NEW" && [ ! -e "$LEG" ] && same "$NEW" "$CUR"'
for pt in after-move after-place; do
    reset old; assert "fault $pt restores the old driver" '! fswap "$pt" install "$NEW" && same "$OLD" "$CUR" && clean'
done
reset old; assert "failed backup move keeps the installed driver" '! fswap backup-EasyVirtualAudio.driver install "$NEW" && same "$OLD" "$CUR" && clean'
reset both; assert "failed legacy backup move restores both bundles" '! fswap backup-DiscordAudioFix.driver install "$NEW" && same "$OLD" "$CUR" && same "$LEGACY" "$LEG" && clean'
reset; assert "failed fresh install leaves nothing behind" '! fswap after-place install "$NEW" && [ ! -e "$CUR" ] && clean'

reset legacy; fswap kill-after-move install "$NEW" || true
assert "kill after move leaves the backup (only working copy) outside HAL" '[ -d "$ST/driver-backup" ] && [ ! -e "$LEG" ]'
assert "retry after a kill recovers and installs" 'swap install "$NEW" && same "$NEW" "$CUR" && [ ! -e "$LEG" ] && clean'
reset legacy; fswap kill-after-move install "$NEW" || true
assert "retry with an invalid source still recovers the old driver" '! swap install "$MISS" && same "$LEGACY" "$LEG" && clean'
reset both; fswap "after-place kill-restore-DiscordAudioFix.driver" install "$NEW" || true
assert "interrupted rollback is finished by the next run" '! swap install "$MISS" && same "$OLD" "$CUR" && same "$LEGACY" "$LEG" && clean'
reset both; fswap "after-place journal-restoring restore-DiscordAudioFix.driver" install "$NEW" || true
assert "a rollback that could not record its state is redone" '! swap install "$MISS" && same "$OLD" "$CUR" && same "$LEGACY" "$LEG" && clean'
reset old; fswap kill-after-move uninstall || true
assert "install after a killed uninstall" 'swap install "$NEW" && same "$NEW" "$CUR" && clean'
reset old; fswap kill-discard uninstall || true
assert "uninstall killed while discarding is finished, not rolled back" '! swap install "$MISS" && [ ! -e "$CUR" ] && clean'
reset legacy; assert "failed backup cleanup keeps the finished install" 'fswap discard install "$NEW" && same "$NEW" "$CUR" && [ ! -e "$LEG" ] && swap install "$NEW" && [ ! -e "$LEG" ] && clean'
reset legacy; fswap kill-journal-discarding install "$NEW" || true
assert "kill during the journal write keeps the new driver alone" '! swap install "$MISS" && same "$NEW" "$CUR" && [ ! -e "$LEG" ] && clean && [ ! -e "$ST/driver-swap.op.tmp" ]'
reset old; assert "an uncommitted uninstall reports failure and keeps the driver" '! fswap "journal-discarding discard" uninstall && same "$OLD" "$CUR" && ! swap install "$MISS" && same "$OLD" "$CUR" && clean'

reset old; chflags uchg "$CUR/Contents/Info.plist"
swap uninstall && r1=0 || r1=1; swap install "$MISS" || true
gone1=0; [ -e "$CUR" ] || gone1=1; chflags -R nouchg "$ST" "$HAL" 2>/dev/null
assert "an undeletable backup never brings an uninstalled driver back" '[ "$r1" = 0 ] && [ "$gone1" = 1 ] && ! swap install "$MISS" && [ ! -e "$CUR" ] && clean'

reset legacy; fswap kill-journal-discarding install "$NEW" || true; rm -f "$TMP/restarts"
assert "a rollback after recovery still restarts coreaudiod" '! EVA_RESTART_LOG="$TMP/restarts" EVA_FAULT=after-move sh "$SWAP" install "$NEW" >/dev/null 2>&1 && same "$NEW" "$CUR" && [ -s "$TMP/restarts" ] && clean'
reset old; fswap kill-restart install "$NEW" || true; rm -f "$TMP/restarts"
assert "a restart lost to a kill is made by the next run" '! EVA_RESTART_LOG="$TMP/restarts" sh "$SWAP" install "$MISS" >/dev/null 2>&1 && same "$NEW" "$CUR" && [ -s "$TMP/restarts" ] && clean'

for op in install uninstall; do
    reset old; rm -f "$TMP/restarts"
    assert "a failed first journal write ($op) changes nothing" '! (EVA_RESTART_LOG="$TMP/restarts" EVA_FAULT="journal-$op" run_op >/dev/null 2>&1) && same "$OLD" "$CUR" && [ ! -e "$TMP/restarts" ] && clean && [ -z "$(ls -A "$ST" 2>/dev/null | grep -vx driver-swap.flock)" ]'
    reset old
    assert "TERM during $op rolls back before exiting" '! (EVA_FAULT=term-after-move run_op >/dev/null 2>&1) && same "$OLD" "$CUR" && clean'
done
reset old; assert "TERM after placing the new driver reports the finished install" 'out=$(EVA_FAULT=term-after-place sh "$SWAP" install "$NEW" 2>/dev/null) && [ "$out" = "installed $CUR" ] && same "$NEW" "$CUR" && clean'

mkdir -p "$TMP/shim"; printf '#!/bin/sh\nexit 1\n' > "$TMP/shim/killall"; printf '#!/bin/sh\nexit 0\n' > "$TMP/shim/pgrep"; chmod +x "$TMP/shim/"*
for op in install uninstall; do
    reset old
    assert "a failed coreaudiod restart fails the $op, keeps the driver and stays pending" '! (PATH="$TMP/shim:$PATH" EVA_SKIP_RESTART=0 run_op >/dev/null 2>&1) && same "$OLD" "$CUR" && [ -e "$ST/restart-pending" ] && [ ! -L "$ST/driver-swap.lock" ] && [ ! -e "$ST/driver-backup" ]'
    rm -f "$ST/restart-pending"
done
reset old; fswap kill-restart install "$NEW" || true; mkdir -p "$TMP/bad2/EasyVirtualAudio.driver/Contents/MacOS"
assert "recovery keeps the backup until coreaudiod restarts" '! PATH="$TMP/shim:$PATH" EVA_SKIP_RESTART=0 sh "$SWAP" install "$TMP/bad2/EasyVirtualAudio.driver" >/dev/null 2>&1 && same "$OLD" "$CUR" && [ -e "$ST/restart-pending" ] && [ ! -e "$ST/driver-backup" ] && [ ! -e "$ST/driver-swap.op" ]'
rm -f "$ST/restart-pending"
reset legacy; fswap kill-restart install "$NEW" || true; mkdir -p "$TMP/bad3/EasyVirtualAudio.driver/Contents/MacOS"
fswap discard install "$TMP/bad3/EasyVirtualAudio.driver" || true
assert "a backup left by a failed cleanup keeps its journal and is discarded" '! swap install "$TMP/bad3/EasyVirtualAudio.driver" && [ ! -e "$LEG" ] && same "$NEW" "$CUR" && clean'

mkdir -p "$TMP/pkgshim"
printf '#!/bin/sh\nif /usr/bin/perl -MFcntl=:flock -e '\''open(my $fh, ">>", shift) or exit 2; flock($fh, LOCK_EX | LOCK_NB) or exit 1'\'' "$EVA_STATE_DIR/driver-swap.flock"\nthen echo "$* unlocked" >> "%s/pkgutil.log"; else echo "$* locked" >> "%s/pkgutil.log"; fi\n' "$TMP" "$TMP" > "$TMP/pkgshim/pkgutil"
chmod +x "$TMP/pkgshim/pkgutil"
reset old; rm -f "$TMP/pkgutil.log"
assert "uninstall forgets the receipt under the swap lock" 'PATH="$TMP/pkgshim:$PATH" sh "$(dirname "$SWAP")/uninstall-driver.sh" >/dev/null 2>&1 && [ "$(cat "$TMP/pkgutil.log" 2>/dev/null)" = "--forget de.sakros.EasyVirtualAudio.driver locked" ] && clean'

for fault in term-journal-committed term-discard term-after-commit; do
    for op in install uninstall; do
        reset old; rm -f "$TMP/pkgutil.log" "$TMP/restarts-6r"
        [ "$op" = install ] && { want="installed"; receipt=""; } || { want="removed"; receipt="--forget de.sakros.EasyVirtualAudio.driver locked"; }
        assert "$fault during $op reports the finished $op" 'out=$(PATH="$TMP/pkgshim:$PATH" EVA_FAULT=$fault EVA_RESTART_LOG="$TMP/restarts-6r" run_op 2>/dev/null) && [ "$out" = "$want $CUR" ] && clean && [ "$(wc -l < "$TMP/restarts-6r" | tr -d " ")" = 1 ] && [ "$(cat "$TMP/pkgutil.log" 2>/dev/null)" = "$receipt" ] && if [ "$op" = install ]; then same "$NEW" "$CUR"; else [ ! -e "$CUR" ]; fi'
    done
done

reset; ln -s ../Gone/DiscordAudioFix.driver "$LEG"
assert "uninstall removes a dangling legacy driver link" 'swap uninstall && [ ! -L "$LEG" ] && clean'
reset; mkdir -p "$TMP/Elsewhere"; rm -rf "$TMP/Elsewhere/DiscordAudioFix.driver"; ditto "$LEGACY" "$TMP/Elsewhere/DiscordAudioFix.driver"
ln -s ../Elsewhere/DiscordAudioFix.driver "$LEG"
assert "a rollback restores a relative symlinked legacy driver" '! fswap after-move install "$NEW" && [ "$(readlink "$LEG")" = ../Elsewhere/DiscordAudioFix.driver ] && same "$LEGACY" "$LEG" && clean'

reset old
EVA_HOLD_LOCK=2 sh "$SWAP" install "$NEW" >"$TMP/a.log" 2>&1 & a=$!; sleep 0.5
sh "$SWAP" uninstall >"$TMP/b.log" 2>&1 & b=$!
wait $a && ra=0 || ra=$?; wait $b && rb=0 || rb=$?
assert "overlapping install + uninstall run one after the other" '[ $ra -eq 0 ] && [ $rb -eq 0 ] && [ ! -e "$CUR" ] && clean'

reset old; mkdir -p "$ST/driver-swap.lock"; ln -s 999999 "$ST/driver-swap.takeover"
assert "pre-release lock leftovers are cleared" 'swap install "$NEW" && same "$NEW" "$CUR" && clean && [ ! -e "$ST/driver-swap.lock" ] && [ ! -L "$ST/driver-swap.takeover" ]'

reset old; mkdir -p "$ST"; ln -s 999999 "$ST/driver-swap.lock"; ln -s 999998 "$ST/driver-swap.takeover"; : > "$TMP/cs.log"
EVA_CS_LOG="$TMP/cs.log" EVA_HOLD_LOCK=12 sh "$SWAP" install "$NEW" >"$TMP/c0.log" 2>&1 & pids="$!"; sleep 1
for i in 1 2 3 4; do EVA_CS_LOG="$TMP/cs.log" EVA_HOLD_LOCK=1 sh "$SWAP" install "$NEW" >"$TMP/c$i.log" 2>&1 & pids="$pids $!"; done
rcs=""; for p in $pids; do wait "$p" && rc_tmp=0 || rc_tmp=$?; rcs="$rcs$rc_tmp"; done
serial=$(awk '$1=="in"{if(o!="")b=1;o=$2;n++}$1=="out"{if(o!=$2)b=1;o=""}END{print(b||o!=""?"no":n)}' "$TMP/cs.log")
assert "overlapping runs enter the critical section one at a time" '[ "$rcs" = 00000 ] && [ "$serial" = 5 ] && same "$NEW" "$CUR" && clean'

reset old; fswap kill-after-move install "$NEW" || true; start=$(date +%s)
assert "a killed run's lock is released with it" 'swap install "$NEW" && [ $(( $(date +%s) - start )) -lt 5 ] && same "$NEW" "$CUR" && clean'
reset both; assert "uninstall removes new and legacy bundles" 'swap uninstall && [ -z "$(ls "$HAL")" ] && clean'
reset old; mkdir -p "$TMP/bad/EasyVirtualAudio.driver/Contents/MacOS"
assert "invalid source refused" '! swap install "$TMP/bad/EasyVirtualAudio.driver" && same "$OLD" "$CUR"'

[ $failures -eq 0 ] && echo "driver-swap: all checks passed" || { echo "driver-swap: $failures failed"; exit 1; }
