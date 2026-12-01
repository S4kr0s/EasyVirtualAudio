#!/bin/sh
# Exercises scripts/driver-swap.sh against a temporary HAL folder, without root and without
# restarting coreaudiod:  scripts/test-driver-swap.sh /path/to/built/EasyVirtualAudio.driver
set -eu

NEW="${1:?usage: test-driver-swap.sh /path/to/EasyVirtualAudio.driver}"
SWAP="$(cd "$(dirname "$0")" && pwd)/driver-swap.sh"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/eva swap test.XXXXXX") # a space on purpose
trap 'chflags -R nouchg "$TMP" 2>/dev/null; rm -rf "$TMP"' EXIT

export EVA_HAL_DIR="$TMP/HAL" EVA_STATE_DIR="$TMP/State" EVA_ALLOW_NONROOT=1 EVA_SKIP_RESTART=1
HAL="$EVA_HAL_DIR"
failures=0
pass() { echo "ok   $*"; }
fail() { echo "FAIL $*"; failures=$((failures + 1)); }

# An "old" driver: the new one re-signed with a marker file, so it differs byte-wise.
OLD="$TMP/old/EasyVirtualAudio.driver"
mkdir -p "$TMP/old"
ditto "$NEW" "$OLD"
mkdir -p "$OLD/Contents/Resources"
echo old > "$OLD/Contents/Resources/marker"
codesign --force --sign - --timestamp=none "$OLD" 2>/dev/null
LEGACY="$TMP/old/DiscordAudioFix.driver"
ditto "$OLD" "$LEGACY"

reset() {
    rm -rf "$HAL" "$EVA_STATE_DIR"
    mkdir -p "$HAL"
    if [ "${1:-}" = old ]; then ditto "$OLD" "$HAL/EasyVirtualAudio.driver"; fi
    if [ "${1:-}" = legacy ]; then ditto "$LEGACY" "$HAL/DiscordAudioFix.driver"; fi
}
same() { diff -r "$1" "$2" >/dev/null 2>&1; }
clean_state() { [ ! -e "$EVA_STATE_DIR/driver-backup" ] && [ ! -e "$EVA_STATE_DIR/driver-swap.lock" ] && [ ! -L "$EVA_STATE_DIR/driver-swap.lock" ] && [ ! -e "$EVA_STATE_DIR/driver-swap.op" ] && [ ! -e "$EVA_STATE_DIR/restart-pending" ]; }

# 1. Plain install over an old driver.
reset old
if sh "$SWAP" install "$NEW" >/dev/null 2>&1 && same "$NEW" "$HAL/EasyVirtualAudio.driver" && clean_state
then pass "install replaces the old driver"; else fail "install replaces the old driver"; fi

# 2. Upgrade from the legacy name: legacy bundle gone, new one in place.
reset legacy
if sh "$SWAP" install "$NEW" >/dev/null 2>&1 && [ ! -e "$HAL/DiscordAudioFix.driver" ] && same "$NEW" "$HAL/EasyVirtualAudio.driver"
then pass "install removes the legacy DiscordAudioFix.driver"; else fail "legacy upgrade"; fi

# 3. Fault after the old driver moved out: old driver restored byte-identical.
for point in after-move after-place; do
    reset old
    if ! EVA_FAULT=$point sh "$SWAP" install "$NEW" >/dev/null 2>&1 && same "$OLD" "$HAL/EasyVirtualAudio.driver" && clean_state
    then pass "fault $point restores the old driver"; else fail "fault $point restore"; fi
done

# 3b. The backup move itself fails (first bundle, or the legacy one after the first moved):
# nothing is deleted, every original is back in place.
reset old
if ! EVA_FAULT=backup-EasyVirtualAudio.driver sh "$SWAP" install "$NEW" >/dev/null 2>&1 && same "$OLD" "$HAL/EasyVirtualAudio.driver" && clean_state
then pass "failed backup move keeps the installed driver"; else fail "failed backup move deleted the driver"; fi
reset old
ditto "$LEGACY" "$HAL/DiscordAudioFix.driver"
if ! EVA_FAULT=backup-DiscordAudioFix.driver sh "$SWAP" install "$NEW" >/dev/null 2>&1 && same "$OLD" "$HAL/EasyVirtualAudio.driver" && same "$LEGACY" "$HAL/DiscordAudioFix.driver" && clean_state
then pass "failed legacy backup move restores both bundles"; else fail "failed legacy backup move"; fi

# 4. Fault during a fresh install leaves no half-installed driver.
reset
if ! EVA_FAULT=after-place sh "$SWAP" install "$NEW" >/dev/null 2>&1 && [ ! -e "$HAL/EasyVirtualAudio.driver" ] && clean_state
then pass "failed fresh install leaves nothing behind"; else fail "failed fresh install"; fi

# 5. Process killed after the move, then a retry: recovered, then installed.
reset legacy
EVA_FAULT=kill-after-move sh "$SWAP" install "$NEW" >/dev/null 2>&1 || true
if [ -d "$EVA_STATE_DIR/driver-backup" ] && [ ! -e "$HAL/DiscordAudioFix.driver" ]; then
    pass "kill after move leaves the backup (only working copy) outside HAL"
else fail "kill after move state"; fi
if sh "$SWAP" install "$NEW" >/dev/null 2>&1 && same "$NEW" "$HAL/EasyVirtualAudio.driver" && [ ! -e "$HAL/DiscordAudioFix.driver" ] && clean_state
then pass "retry after a kill recovers and installs"; else fail "retry after kill"; fi

# 5b. Killed upgrade, then a retry with a missing source: refused, but recovered first.
reset legacy
EVA_FAULT=kill-after-move sh "$SWAP" install "$NEW" >/dev/null 2>&1 || true
if ! sh "$SWAP" install "$TMP/missing/EasyVirtualAudio.driver" >/dev/null 2>&1 && same "$LEGACY" "$HAL/DiscordAudioFix.driver" && clean_state
then pass "retry with an invalid source still recovers the old driver"; else fail "invalid source left the driver outside HAL"; fi

# 5c. A rollback killed half-way (current name restored, legacy still in the backup), then a
# retry with a missing source: the rollback is finished, nothing is discarded.
reset old
ditto "$LEGACY" "$HAL/DiscordAudioFix.driver"
EVA_FAULT="after-place kill-restore-DiscordAudioFix.driver" sh "$SWAP" install "$NEW" >/dev/null 2>&1 || true
if ! sh "$SWAP" install "$TMP/missing/EasyVirtualAudio.driver" >/dev/null 2>&1 && same "$OLD" "$HAL/EasyVirtualAudio.driver" && same "$LEGACY" "$HAL/DiscordAudioFix.driver" && clean_state
then pass "interrupted rollback is finished by the next run"; else fail "interrupted rollback discarded the legacy original"; fi

# 5d. Recording "restoring" fails during the rollback of a failed upgrade (both bundles), and the
# legacy restore fails too; a retry with a missing source still brings back both originals.
reset old
ditto "$LEGACY" "$HAL/DiscordAudioFix.driver"
EVA_FAULT="after-place journal-restoring restore-DiscordAudioFix.driver" sh "$SWAP" install "$NEW" >/dev/null 2>&1 || true
if ! sh "$SWAP" install "$TMP/missing/EasyVirtualAudio.driver" >/dev/null 2>&1 && same "$OLD" "$HAL/EasyVirtualAudio.driver" && same "$LEGACY" "$HAL/DiscordAudioFix.driver" && clean_state
then pass "a rollback that could not record its state is redone"; else fail "recovery discarded the original legacy driver"; fi

# 6. Killed uninstall, then an install: the interrupted uninstall is rolled back first.
reset old
EVA_FAULT=kill-after-move sh "$SWAP" uninstall >/dev/null 2>&1 || true
if sh "$SWAP" install "$NEW" >/dev/null 2>&1 && same "$NEW" "$HAL/EasyVirtualAudio.driver" && clean_state
then pass "install after a killed uninstall"; else fail "install after killed uninstall"; fi

# 6b. Uninstall killed while it discards the backup, then an install with a missing source:
# the uninstall is finished (nothing put back), not rolled back from a half-deleted backup.
reset old
EVA_FAULT=kill-discard sh "$SWAP" uninstall >/dev/null 2>&1 || true
if ! sh "$SWAP" install "$TMP/missing/EasyVirtualAudio.driver" >/dev/null 2>&1 && [ ! -e "$HAL/EasyVirtualAudio.driver" ] && clean_state
then pass "uninstall killed while discarding is finished, not rolled back"; else fail "killed discard put the deleted driver back"; fi

# 6c. The backup cleanup fails after an upgrade from the legacy name: the install stands (new
# driver only, no legacy bundle back in HAL) and the next run finishes the cleanup.
reset legacy
if EVA_FAULT=discard sh "$SWAP" install "$NEW" >/dev/null 2>&1 && same "$NEW" "$HAL/EasyVirtualAudio.driver" && [ ! -e "$HAL/DiscordAudioFix.driver" ] \
    && sh "$SWAP" install "$NEW" >/dev/null 2>&1 && [ ! -e "$HAL/DiscordAudioFix.driver" ] && clean_state
then pass "failed backup cleanup keeps the finished install"; else fail "failed backup cleanup rolled the install back"; fi

# 6d. Killed while writing the "discarding" journal after a legacy upgrade, then a retry with a
# missing source: the journal still says install-placing, so the new driver stays and the legacy
# bundle is not put back next to it.
reset legacy
EVA_FAULT=kill-journal-discarding sh "$SWAP" install "$NEW" >/dev/null 2>&1 || true
if ! sh "$SWAP" install "$TMP/missing/EasyVirtualAudio.driver" >/dev/null 2>&1 && same "$NEW" "$HAL/EasyVirtualAudio.driver" && [ ! -e "$HAL/DiscordAudioFix.driver" ] && clean_state && [ ! -e "$EVA_STATE_DIR/driver-swap.op.tmp" ]
then pass "kill during the journal write keeps the new driver alone"; else fail "kill during the journal write restored the legacy driver"; fi

# 6e. The "discarding" journal cannot be written at the end of an uninstall: the uninstall is
# not committed, so it reports failure and keeps the driver, and a later run leaves it alone.
reset old
if ! EVA_FAULT="journal-discarding discard" sh "$SWAP" uninstall >/dev/null 2>&1 && same "$OLD" "$HAL/EasyVirtualAudio.driver" \
    && ! sh "$SWAP" install "$TMP/missing/EasyVirtualAudio.driver" >/dev/null 2>&1 && same "$OLD" "$HAL/EasyVirtualAudio.driver" && clean_state
then pass "an uncommitted uninstall reports failure and keeps the driver"; else fail "uninstall reported success but the retry put the driver back"; fi

# 6f. The finished uninstall's backup can't be deleted (an immutable file in it): the uninstall
# stands, every later run leaves the driver removed, and once the file can go the cleanup ends.
reset old
chflags uchg "$HAL/EasyVirtualAudio.driver/Contents/Info.plist"
if sh "$SWAP" uninstall >/dev/null 2>&1; then r1=0; else r1=1; fi
sh "$SWAP" install "$TMP/missing/EasyVirtualAudio.driver" >/dev/null 2>&1 || true
gone1=0; [ -e "$HAL/EasyVirtualAudio.driver" ] || gone1=1
chflags -R nouchg "$EVA_STATE_DIR" "$HAL" 2>/dev/null
if [ "$r1" = 0 ] && [ "$gone1" = 1 ] && ! sh "$SWAP" install "$TMP/missing/EasyVirtualAudio.driver" >/dev/null 2>&1 \
    && [ ! -e "$HAL/EasyVirtualAudio.driver" ] && clean_state
then pass "an undeletable backup never brings an uninstalled driver back"; else fail "retry restored a successfully uninstalled driver"; fi

# 6g. A legacy upgrade killed after placing the new driver (before coreaudiod restarted), then
# an install that fails and rolls back: the HAL folder changed since the daemon last loaded it,
# so the failed run still restarts coreaudiod.
reset legacy
EVA_FAULT=kill-journal-discarding sh "$SWAP" install "$NEW" >/dev/null 2>&1 || true
rm -f "$TMP/restarts"
if ! EVA_RESTART_LOG="$TMP/restarts" EVA_FAULT=after-move sh "$SWAP" install "$NEW" >/dev/null 2>&1 \
    && same "$NEW" "$HAL/EasyVirtualAudio.driver" && [ -s "$TMP/restarts" ] && clean_state
then pass "a rollback after recovery still restarts coreaudiod"; else fail "coreaudiod kept serving the old driver after recovery and rollback"; fi

# 6h. Killed right before restarting coreaudiod: the next run (even one that fails) restarts it.
reset old
EVA_FAULT=kill-restart sh "$SWAP" install "$NEW" >/dev/null 2>&1 || true
rm -f "$TMP/restarts"
if ! EVA_RESTART_LOG="$TMP/restarts" sh "$SWAP" install "$TMP/missing/EasyVirtualAudio.driver" >/dev/null 2>&1 \
    && same "$NEW" "$HAL/EasyVirtualAudio.driver" && [ -s "$TMP/restarts" ] && clean_state
then pass "a restart lost to a kill is made by the next run"; else fail "a kill before the restart left coreaudiod on the old driver"; fi

# 6i. The first journal entry can't be written: nothing moved, so no restart, no stray files.
for op in install uninstall; do
    reset old
    rm -f "$TMP/restarts"
    if [ "$op" = install ]; then set -- install "$NEW"; else set -- uninstall; fi
    if ! EVA_RESTART_LOG="$TMP/restarts" EVA_FAULT="journal-$op" sh "$SWAP" "$@" >/dev/null 2>&1 \
        && same "$OLD" "$HAL/EasyVirtualAudio.driver" && [ ! -e "$TMP/restarts" ] && clean_state \
        && [ -z "$(ls -A "$EVA_STATE_DIR" 2>/dev/null | grep -vx driver-swap.flock)" ]
    then pass "a failed first journal write ($op) changes nothing"; else fail "a failed first journal write ($op) left files or restarted coreaudiod"; fi
done
set --

# 6j. TERM after the old driver moved to the backup, before the new one landed: the run rolls
# back before it exits, so the HAL folder is never left without a driver.
for op in install uninstall; do
    reset old
    if [ "$op" = install ]; then set -- install "$NEW"; else set -- uninstall; fi
    if ! EVA_FAULT=term-after-move sh "$SWAP" "$@" >/dev/null 2>&1 \
        && same "$OLD" "$HAL/EasyVirtualAudio.driver" && clean_state
    then pass "TERM during $op rolls back before exiting"; else fail "TERM during $op left the HAL folder without its driver"; fi
done
set --

# 6q. TERM once the new driver is in place (or only the backup's cleanup is left): recovery
# commits the operation, so the run reports success, not "the previous driver was kept".
reset old
if out=$(EVA_FAULT=term-after-place sh "$SWAP" install "$NEW" 2>/dev/null) && [ "$out" = "installed $HAL/EasyVirtualAudio.driver" ] \
    && same "$NEW" "$HAL/EasyVirtualAudio.driver" && clean_state
then pass "TERM after placing the new driver reports the finished install"; else fail "TERM after placing the new driver reported failure or left it half done ($out)"; fi

# 6k. coreaudiod can't be restarted (killall fails while it still runs): install and uninstall
# report failure, keep the previous driver (as the app then says) and keep restart-pending for
# the next run. Shims stand in for killall and pgrep.
mkdir -p "$TMP/shim"
printf '#!/bin/sh\nexit 1\n' > "$TMP/shim/killall"
printf '#!/bin/sh\nexit 0\n' > "$TMP/shim/pgrep"
chmod +x "$TMP/shim/killall" "$TMP/shim/pgrep"
for op in install uninstall; do
    reset old
    if [ "$op" = install ]; then set -- install "$NEW"; else set -- uninstall; fi
    if ! PATH="$TMP/shim:$PATH" EVA_SKIP_RESTART=0 sh "$SWAP" "$@" >/dev/null 2>&1 \
        && same "$OLD" "$HAL/EasyVirtualAudio.driver" && [ -e "$EVA_STATE_DIR/restart-pending" ] \
        && [ ! -L "$EVA_STATE_DIR/driver-swap.lock" ] && [ ! -e "$EVA_STATE_DIR/driver-backup" ]
    then pass "a failed coreaudiod restart fails the $op, keeps the driver and stays pending"
    else fail "a failed coreaudiod restart lost the previous driver or its marker ($op)"; fi
    rm -f "$EVA_STATE_DIR/restart-pending"
done
set --

# 6n. An install killed just before the coreaudiod restart, then a retry (here with an invalid
# source) while coreaudiod can't be restarted: recovery keeps the backup until the restart works,
# so the previous driver goes back instead of being deleted.
reset old
EVA_FAULT=kill-restart sh "$SWAP" install "$NEW" >/dev/null 2>&1 || true
mkdir -p "$TMP/bad2/EasyVirtualAudio.driver/Contents/MacOS"
if ! PATH="$TMP/shim:$PATH" EVA_SKIP_RESTART=0 sh "$SWAP" install "$TMP/bad2/EasyVirtualAudio.driver" >/dev/null 2>&1 \
    && same "$OLD" "$HAL/EasyVirtualAudio.driver" && [ -e "$EVA_STATE_DIR/restart-pending" ] \
    && [ ! -e "$EVA_STATE_DIR/driver-backup" ] && [ ! -e "$EVA_STATE_DIR/driver-swap.op" ]
then pass "recovery keeps the backup until coreaudiod restarts"; else fail "recovery deleted the previous driver before a restart that failed"; fi
rm -f "$EVA_STATE_DIR/restart-pending"

# 6o. A legacy upgrade killed before the restart, then a retry whose recovery commits but can't
# delete the backup: the journal stays with the backup, so the next run discards it instead of
# putting DiscordAudioFix.driver back next to the committed driver.
reset legacy
EVA_FAULT=kill-restart sh "$SWAP" install "$NEW" >/dev/null 2>&1 || true
mkdir -p "$TMP/bad3/EasyVirtualAudio.driver/Contents/MacOS"
EVA_FAULT=discard sh "$SWAP" install "$TMP/bad3/EasyVirtualAudio.driver" >/dev/null 2>&1 || true
if ! sh "$SWAP" install "$TMP/bad3/EasyVirtualAudio.driver" >/dev/null 2>&1 \
    && [ ! -e "$HAL/DiscordAudioFix.driver" ] && same "$NEW" "$HAL/EasyVirtualAudio.driver" && clean_state
then pass "a backup left by a failed cleanup keeps its journal and is discarded"; else fail "a backup without its journal was put back next to the committed driver"; fi

# 6p. uninstall-driver.sh forgets the driver's receipt while the swap lock is still held (a pkg
# install waiting for the lock then keeps its own receipt). A pkgutil shim checks the lock.
mkdir -p "$TMP/pkgshim"
cat > "$TMP/pkgshim/pkgutil" <<SHIM
#!/bin/sh
if /usr/bin/perl -MFcntl=:flock -e 'open(my \$fh, ">>", shift) or exit 2; flock(\$fh, LOCK_EX | LOCK_NB) or exit 1' "\$EVA_STATE_DIR/driver-swap.flock"
then echo "\$* unlocked" >> "$TMP/pkgutil.log"; else echo "\$* locked" >> "$TMP/pkgutil.log"; fi
SHIM
chmod +x "$TMP/pkgshim/pkgutil"
reset old
rm -f "$TMP/pkgutil.log"
if PATH="$TMP/pkgshim:$PATH" sh "$(dirname "$SWAP")/uninstall-driver.sh" >/dev/null 2>&1 \
    && [ "$(cat "$TMP/pkgutil.log" 2>/dev/null)" = "--forget de.sakros.EasyVirtualAudio.driver locked" ] && clean_state
then pass "uninstall forgets the receipt under the swap lock"; else fail "the receipt was forgotten outside the lock ($(cat "$TMP/pkgutil.log" 2>/dev/null))"; fi

# 6r. TERM after the commit point (during the backup's cleanup, or once the journal is gone):
# the run reports the finished operation, restarts coreaudiod only the once (a second restart that
# failed would report the finished operation as failed), and a finished uninstall still forgets
# its receipt.
for fault in term-journal-committed term-discard term-after-commit; do
    for op in install uninstall; do
        reset old
        rm -f "$TMP/pkgutil.log" "$TMP/restarts-6r"
        if [ "$op" = install ]; then set -- install "$NEW"; want="installed"; receipt=""
        else set -- uninstall; want="removed"; receipt="--forget de.sakros.EasyVirtualAudio.driver locked"; fi
        if out=$(PATH="$TMP/pkgshim:$PATH" EVA_FAULT=$fault EVA_RESTART_LOG="$TMP/restarts-6r" sh "$SWAP" "$@" 2>/dev/null) \
            && [ "$out" = "$want $HAL/EasyVirtualAudio.driver" ] && clean_state \
            && [ "$(wc -l < "$TMP/restarts-6r" | tr -d ' ')" = 1 ] \
            && [ "$(cat "$TMP/pkgutil.log" 2>/dev/null)" = "$receipt" ] \
            && if [ "$op" = install ]; then same "$NEW" "$HAL/EasyVirtualAudio.driver"; else [ ! -e "$HAL/EasyVirtualAudio.driver" ]; fi
        then pass "$fault during $op reports the finished $op"; else fail "$fault during $op reported failure, kept the receipt or left it half done ($out; $(cat "$TMP/pkgutil.log" 2>/dev/null))"; fi
    done
done
set --

# 6m. A symlinked legacy driver whose target is gone: uninstall removes the dangling link.
reset
ln -s ../Gone/DiscordAudioFix.driver "$HAL/DiscordAudioFix.driver"
if sh "$SWAP" uninstall >/dev/null 2>&1 && [ ! -L "$HAL/DiscordAudioFix.driver" ] && clean_state
then pass "uninstall removes a dangling legacy driver link"; else fail "uninstall left a dangling legacy driver link"; fi

# 6l. A legacy bundle installed as a relative symlink (it dangles once moved to the backup) is
# put back by a rollback, not deleted with the backup.
reset
mkdir -p "$TMP/Elsewhere"
rm -rf "$TMP/Elsewhere/DiscordAudioFix.driver"
ditto "$LEGACY" "$TMP/Elsewhere/DiscordAudioFix.driver"
ln -s ../Elsewhere/DiscordAudioFix.driver "$HAL/DiscordAudioFix.driver"
if ! EVA_FAULT=after-move sh "$SWAP" install "$NEW" >/dev/null 2>&1 \
    && [ "$(readlink "$HAL/DiscordAudioFix.driver")" = ../Elsewhere/DiscordAudioFix.driver ] \
    && same "$LEGACY" "$HAL/DiscordAudioFix.driver" && clean_state
then pass "a rollback restores a relative symlinked legacy driver"; else fail "a rollback deleted a relative symlinked legacy driver"; fi

# 7. Overlapping install and uninstall: serialized, final state is one of the two valid ends.
reset old
EVA_HOLD_LOCK=2 sh "$SWAP" install "$NEW" >"$TMP/a.log" 2>&1 &
a=$!
sleep 0.5
sh "$SWAP" uninstall >"$TMP/b.log" 2>&1 &
b=$!
rc_tmp=0; wait $a || rc_tmp=$?; ra=$rc_tmp
rc_tmp=0; wait $b || rc_tmp=$?; rb=$rc_tmp
if [ $ra -eq 0 ] && [ $rb -eq 0 ] && [ ! -e "$HAL/EasyVirtualAudio.driver" ] && clean_state
then pass "overlapping install + uninstall run one after the other"; else fail "overlap (install $ra, uninstall $rb)"; fi

# 8. Locks left by pre-release builds (a symlink to a dead pid, a directory, a takeover link)
# block nothing and are cleared.
reset old
mkdir -p "$EVA_STATE_DIR/driver-swap.lock"
ln -s 999999 "$EVA_STATE_DIR/driver-swap.takeover"
if sh "$SWAP" install "$NEW" >/dev/null 2>&1 && same "$NEW" "$HAL/EasyVirtualAudio.driver" && clean_state \
    && [ ! -e "$EVA_STATE_DIR/driver-swap.lock" ] && [ ! -L "$EVA_STATE_DIR/driver-swap.takeover" ]
then pass "pre-release lock leftovers are cleared"; else fail "a pre-release lock leftover blocked the run"; fi

# 8b. Never two runs in the critical section: five overlapping runs (the first holds the lock
# for 12 s, longer than any staleness timeout, with pre-release leftovers lying around) enter
# one after the other. EVA_CS_LOG records each run's entry and exit.
reset old
mkdir -p "$EVA_STATE_DIR"
ln -s 999999 "$EVA_STATE_DIR/driver-swap.lock"; ln -s 999998 "$EVA_STATE_DIR/driver-swap.takeover"
: > "$TMP/cs.log"
EVA_CS_LOG="$TMP/cs.log" EVA_HOLD_LOCK=12 sh "$SWAP" install "$NEW" >"$TMP/c0.log" 2>&1 &
pids="$!"
sleep 1
for i in 1 2 3 4; do
    EVA_CS_LOG="$TMP/cs.log" EVA_HOLD_LOCK=1 sh "$SWAP" install "$NEW" >"$TMP/c$i.log" 2>&1 &
    pids="$pids $!"
done
rcs=""
for p in $pids; do rc_tmp=0; wait "$p" || rc_tmp=$?; rcs="$rcs$rc_tmp"; done
serial=$(awk '$1 == "in" { if (open != "") bad = 1; open = $2; n++ } $1 == "out" { if (open != $2) bad = 1; open = "" } END { print (bad || open != "" ? "no" : n) }' "$TMP/cs.log")
if [ "$rcs" = 00000 ] && [ "$serial" = 5 ] && same "$NEW" "$HAL/EasyVirtualAudio.driver" && clean_state
then pass "overlapping runs enter the critical section one at a time"; else fail "runs overlapped (rc $rcs, log: $(tr '\n' ' ' < "$TMP/cs.log"))"; fi

# 8c. A run killed while it holds the lock releases it: the next run starts at once.
reset old
EVA_FAULT=kill-after-move sh "$SWAP" install "$NEW" >/dev/null 2>&1 || true
start=$(date +%s)
if sh "$SWAP" install "$NEW" >/dev/null 2>&1 && [ $(( $(date +%s) - start )) -lt 5 ] \
    && same "$NEW" "$HAL/EasyVirtualAudio.driver" && clean_state
then pass "a killed run's lock is released with it"; else fail "a killed run's lock held up the next run"; fi

# 9. Uninstall removes both names.
reset legacy; ditto "$OLD" "$HAL/EasyVirtualAudio.driver"
if sh "$SWAP" uninstall >/dev/null 2>&1 && [ -z "$(ls "$HAL")" ] && clean_state
then pass "uninstall removes new and legacy bundles"; else fail "uninstall"; fi

# 10. An invalid source is refused before anything moves.
reset old
mkdir -p "$TMP/bad/EasyVirtualAudio.driver/Contents/MacOS"
if ! sh "$SWAP" install "$TMP/bad/EasyVirtualAudio.driver" >/dev/null 2>&1 && same "$OLD" "$HAL/EasyVirtualAudio.driver"
then pass "invalid source refused"; else fail "invalid source"; fi

[ $failures -eq 0 ] && echo "driver-swap: all checks passed" || { echo "driver-swap: $failures failed"; exit 1; }
