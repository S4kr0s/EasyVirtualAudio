#!/bin/bash
# Release rehearsal checks with throwaway Sparkle keys made in a temp folder (no keychain, no
# notarization, no upload; needs the Developer ID Application identity):
#  - a failed build leaves RELEASE_DIR's previous package and appcast untouched;
#  - a good build keeps RELEASE_DIR's other files (older packages) and packages the app from
#    make's BUILD folder; the driver is signed again when the signing identity changes;
#  - publish-release.sh refuses an unsigned package and an unstapled one, each on its own,
#    without calling gh;
#  - publish-release.sh refuses an app whose Sparkle key is not the expected one;
#  - a build stopped between replacing the package and the appcast is never published, and the
#    next build restores the previous pair (also when that restore is itself stopped).
#  - a tag on another commit is refused; publish-release.sh publishes only without arguments;
#  - a plain make can't replace the app a release is packaging. MAKEFILE tests another Makefile;
#  - publish refuses a GitHub tag on another commit than the build's; the notes are in the appcast;
#  - the notes are exactly the named version's CHANGELOG section.
# Usage: scripts/test-release.sh   (make release-test). BUILD_SH and PUBLISH_SH test other copies.
set -u
cd "$(dirname "$0")/.."
BUILD_SH="${BUILD_SH:-./build.sh}"
PUBLISH_SH="${PUBLISH_SH:-scripts/publish-release.sh}"
MAKEFILE="${MAKEFILE:-Makefile}"
VERSION=$(tr -d '[:space:]' < VERSION)
T=$(mktemp -d "${TMPDIR:-/tmp}/eva-release-test.XXXXXX")
trap 'rm -rf "$T"' EXIT
failures=0
pass() { echo "ok   $*"; }
fail() { echo "FAIL $*"; failures=$((failures + 1)); }

# Ed25519 keys in Sparkle's format: base64 of the 32-byte seed and of the public key.
openssl genpkey -algorithm ed25519 -out "$T/key.pem" 2>/dev/null
openssl pkey -in "$T/key.pem" -outform DER | tail -c 32 | base64 > "$T/private_ed_key"
openssl pkey -in "$T/key.pem" -pubout -outform DER | tail -c 32 | base64 > "$T/public_ed_key"
openssl rand 32 | base64 > "$T/other_public_ed_key"
echo garbage > "$T/bad_private_key"

CACHE_SPM="${SPM_SCRATCH:-${CACHE:-$HOME/Library/Caches/EasyVirtualAudio}/spm}"
REL="$T/release"
mkdir -p "$REL" "$T/bin"
echo older > "$REL/EasyVirtualAudio-0.9.0.pkg"
echo keep > "$REL/unrelated.txt"
echo previous > "$REL/EasyVirtualAudio-$VERSION.pkg"
echo previous > "$REL/appcast.xml"
# gh api (publish's look at the tag on GitHub) answers offline: an annotated tag whose commit is
# HEAD, or EVA_TEST_TAG_COMMIT. Every other gh call is logged in gh-calls.
cat > "$T/bin/gh" <<SHIM
#!/bin/sh
if [ "\$1" = api ]; then
    [ -z "\${EVA_TEST_NO_TAG:-}" ] || exit 1
    case "\$2" in */git/ref/tags/*) echo "tag 1111111111111111111111111111111111111111" ;;
                   *) echo "commit \${EVA_TEST_TAG_COMMIT:-\$(git rev-parse HEAD)}" ;; esac
    exit 0
fi
echo "\$@" >> "$T/gh-calls"
SHIM
chmod +x "$T/bin/gh"
unset SPARKLE_PRIVATE_KEY SPARKLE_PUBLIC_KEY
export RELEASE_DIR="$REL" SPARKLE_PUBLIC_KEY_FILE="$T/public_ed_key" PATH="$T/bin:$PATH"
SPARKLE_PUBLIC_KEY=$(cat "$T/public_ed_key")
export SPARKLE_PUBLIC_KEY
rehearse() { bash "$BUILD_SH" --release --unsigned-pkg --skip-notarize --tag "v$VERSION"; }

# 1. The appcast can't be signed (after the package is built): the previous output stays.
# The build must get that far: a run that stops earlier (no identity, say) proves nothing.
# The build names its SwiftPM scratch folder (SPM_SCRATCH, the usual one spelled differently so
# nothing is rebuilt), and sign_update must come from there.
if ! SPM_SCRATCH="$(dirname "$CACHE_SPM")/./spm" SPARKLE_PRIVATE_KEY_FILE="$T/bad_private_key" rehearse > "$T/build1.log" 2>&1 \
    && grep -q "^==> writing appcast.xml" "$T/build1.log" && grep -q "sign_update could not sign the package" "$T/build1.log" \
    && grep -qF "sign_update: $(dirname "$CACHE_SPM")/./spm/" "$T/build1.log" \
    && [ "$(cat "$REL/EasyVirtualAudio-$VERSION.pkg")" = previous ] && [ "$(cat "$REL/appcast.xml")" = previous ]
then pass "a build that fails signing the appcast keeps the previous package and appcast"; else fail "the appcast signing failure was not reached, or it deleted the previous output (see $T/build1.log)"; tail -3 "$T/build1.log"; fi

# 2. A good build replaces only this version's files. It builds into its own BUILD folder.
# Its package work folder is its own too: another build's work (in another release folder, or
# in the cache where builds used to share one) is left alone, and its own is gone when done.
CACHE_DIR="${CACHE:-$HOME/Library/Caches/EasyVirtualAudio}"
mkdir -p "$T/other-release/.pkg-work" "$CACHE_DIR/pkg-work"
echo busy > "$T/other-release/.pkg-work/inputs"
echo busy > "$CACHE_DIR/pkg-work/eva-release-test-$$"
mkdir -p "$T/bld/obj" && echo stale > "$T/bld/obj/stale-object"
if BUILD="$T/bld" SPARKLE_PRIVATE_KEY_FILE="$T/private_ed_key" rehearse > "$T/build2.log" 2>&1 \
    && [ ! -e "$T/bld/obj/stale-object" ] \
    && [ -e "$T/other-release/.pkg-work/inputs" ] && [ -e "$CACHE_DIR/pkg-work/eva-release-test-$$" ] && [ ! -e "$REL/.pkg-work" ] && [ ! -e "$REL/.app-work" ] \
    && [ "$(cat "$REL/EasyVirtualAudio-0.9.0.pkg")" = older ] && [ "$(cat "$REL/unrelated.txt")" = keep ] \
    && [ "$(cat "$REL/EasyVirtualAudio-$VERSION.pkg")" != previous ] \
    && grep -q "<sparkle:shortVersionString>$VERSION<" "$REL/appcast.xml"
then pass "a build keeps older packages, other files and other builds' work"; else fail "a build lost other files in RELEASE_DIR or another build's work (see $T/build2.log)"; tail -3 "$T/build2.log"; fi
rm -f "$CACHE_DIR/pkg-work/eva-release-test-$$"; rmdir "$CACHE_DIR/pkg-work" 2>/dev/null || true

# 2b. The package holds the app make built in BUILD, not one from the default build folder.
pkgutil --expand-full "$REL/EasyVirtualAudio-$VERSION.pkg" "$T/expanded" >/dev/null 2>&1
built=$(/usr/libexec/PlistBuddy -c "Print :DAFBuildID" "$T/bld/EasyVirtualAudio.app/Contents/Info.plist" 2>/dev/null)
packaged=$(/usr/libexec/PlistBuddy -c "Print :DAFBuildID" "$T/expanded/app.pkg/Payload/EasyVirtualAudio.app/Contents/Info.plist" 2>/dev/null)
if [ -n "$built" ] && [ "$built" = "$packaged" ]
then pass "the package holds the app built in BUILD"; else fail "the package holds build '$packaged', BUILD has '$built'"; fi

# 2c. The same driver binary signed with another identity is signed again (here back to ad hoc).
if make -s driver BUILD="$T/bld" > "$T/driver.log" 2>&1 \
    && codesign -dv "$T/bld/EasyVirtualAudio.driver" 2>&1 | grep -q "Signature=adhoc"
then pass "the driver is signed again when the signing identity changes"; else fail "the driver kept its old signature after SIGN_ID changed"; fi

PKG_SUM=$(cksum < "$REL/EasyVirtualAudio-$VERSION.pkg")
CAST_SUM=$(cksum < "$REL/appcast.xml")

# 3. Each publish check refuses on its own. No Developer ID Installer certificate or notary
# ticket is available here, so one check at a time is made to see a ready package:
# 3a. pkgutil reports a Developer ID Installer signature; only the missing ticket remains.
mkdir -p "$T/signed-bin" "$T/stapled-bin"
cat > "$T/signed-bin/pkgutil" <<EOF
#!/bin/sh
if [ "\$1" = --check-signature ]; then echo "   1. Developer ID Installer: Test (\${TEAM_ID:-J82ZL7RLSF})"; exit 0; fi
exec /usr/sbin/pkgutil "\$@"
EOF
# 3b. stapler reports a valid ticket; only the missing Installer signature remains.
cat > "$T/stapled-bin/xcrun" <<EOF
#!/bin/sh
[ "\$1" = stapler ] && exit 0
exec /usr/bin/xcrun "\$@"
EOF
chmod +x "$T/signed-bin/pkgutil" "$T/stapled-bin/xcrun"
if ! PATH="$T/signed-bin:$PATH" bash "$PUBLISH_SH" > "$T/publish1a.log" 2>&1 \
    && grep -q "no stapled notarization ticket" "$T/publish1a.log" && ! grep -q "not signed with" "$T/publish1a.log" \
    && [ ! -e "$T/gh-calls" ]
then pass "publish refuses a signed package without a stapled ticket"; else fail "publish did not refuse an unstapled package (see $T/publish1a.log)"; fi
if ! PATH="$T/stapled-bin:$PATH" bash "$PUBLISH_SH" > "$T/publish1b.log" 2>&1 \
    && grep -q "not signed with" "$T/publish1b.log" && ! grep -q "no stapled notarization ticket" "$T/publish1b.log" \
    && [ ! -e "$T/gh-calls" ]
then pass "publish refuses a stapled package without an Installer signature"; else fail "publish did not refuse an unsigned package (see $T/publish1b.log)"; fi

# 4. The app inside carries a key installed apps don't trust: refused, even as a dry run.
if ! SPARKLE_PUBLIC_KEY_FILE="$T/other_public_ed_key" bash "$PUBLISH_SH" --dry-run > "$T/publish2.log" 2>&1 \
    && grep -q "not the expected key" "$T/publish2.log"
then pass "publish refuses an app with an unexpected Sparkle key"; else fail "publish accepted an app signed for another Sparkle key"; fi

# 5. With the expected key the dry run gets to the gh command.
if bash "$PUBLISH_SH" --dry-run > "$T/publish3.log" 2>&1 && grep -q "would run:" "$T/publish3.log"
then pass "publish dry run passes with the expected key"; else fail "publish dry run failed with the expected key"; tail -3 "$T/publish3.log"; fi
# 5b. A build replaces the package after publish checked it: publish still uploads the package
# it verified.
cp "$REL/EasyVirtualAudio-$VERSION.pkg" "$T/verified.pkg"
if EVA_PUBLISH_FAULT=after-verify bash "$PUBLISH_SH" --dry-run > "$T/publish3b.log" 2>&1 \
    && grep -qF "upload: EasyVirtualAudio-$VERSION.pkg $(cksum < "$T/verified.pkg")" "$T/publish3b.log"
then pass "publish uploads the package it verified"; else fail "publish would upload a package replaced after its checks (see $T/publish3b.log)"; fi
cp "$T/verified.pkg" "$REL/EasyVirtualAudio-$VERSION.pkg"

# 6. A build stopped after replacing the package but before the appcast: publish refuses even
# a dry run, and the next build (here one that fails later) first restores the previous pair.
if ! EVA_RELEASE_FAULT="after-EasyVirtualAudio-$VERSION.pkg" SPARKLE_PRIVATE_KEY_FILE="$T/private_ed_key" \
        rehearse > "$T/build3.log" 2>&1 \
    && [ "$(cksum < "$REL/EasyVirtualAudio-$VERSION.pkg")" != "$PKG_SUM" ] \
    && ! bash "$PUBLISH_SH" --dry-run > "$T/publish4.log" 2>&1 && grep -q "\.replacing exists" "$T/publish4.log"
then pass "publish refuses a half-replaced package and appcast"; else fail "a half-replaced release was not caught (see $T/build3.log, $T/publish4.log)"; fi
# The restore itself is stopped after the package is back; the run after that finishes it and
# must not take the consumed backup for "there was no package".
if ! EVA_RELEASE_FAULT="restored-EasyVirtualAudio-$VERSION.pkg" SPARKLE_PRIVATE_KEY_FILE="$T/bad_private_key" \
        rehearse > "$T/build4a.log" 2>&1 \
    && [ "$(cksum < "$REL/EasyVirtualAudio-$VERSION.pkg")" = "$PKG_SUM" ] && [ -d "$REL/.replacing" ]
then pass "a restore stopped half-way keeps its backup"; else fail "a restore stopped half-way lost its backup (see $T/build4a.log)"; fi
if ! SPARKLE_PRIVATE_KEY_FILE="$T/bad_private_key" rehearse > "$T/build4.log" 2>&1 \
    && [ "$(cksum < "$REL/EasyVirtualAudio-$VERSION.pkg")" = "$PKG_SUM" ] && [ "$(cksum < "$REL/appcast.xml")" = "$CAST_SUM" ] \
    && [ ! -e "$REL/.replacing" ] && bash "$PUBLISH_SH" --dry-run > "$T/publish5.log" 2>&1
then pass "the next build restores the previous package and appcast"; else fail "the previous pair was not restored (see $T/build4.log)"; fi

# 7. A good build stopped while deleting its backup (name list gone, package link gone): the
# next run keeps the new package and appcast and only clears the leftovers.
if ! EVA_RELEASE_FAULT=cleanup SPARKLE_PRIVATE_KEY_FILE="$T/private_ed_key" rehearse > "$T/build5.log" 2>&1 \
    && grep -q "fault injected while deleting" "$T/build5.log"
then
    NEW_PKG_SUM=$(cksum < "$REL/EasyVirtualAudio-$VERSION.pkg"); NEW_CAST_SUM=$(cksum < "$REL/appcast.xml")
    if ! SPARKLE_PRIVATE_KEY_FILE="$T/bad_private_key" rehearse > "$T/build6.log" 2>&1 \
        && [ "$(cksum < "$REL/EasyVirtualAudio-$VERSION.pkg" 2>/dev/null)" = "$NEW_PKG_SUM" ] \
        && [ "$(cksum < "$REL/appcast.xml")" = "$NEW_CAST_SUM" ] && [ ! -e "$REL/.replacing" ]
    then pass "a stopped backup cleanup keeps the new package and appcast"; else fail "the run after a stopped backup cleanup lost the new package (see $T/build6.log)"; fi
else fail "the cleanup fault was not reached (see $T/build5.log)"; fi

# 8. A second build on the same release folder while one runs (here: the lock held) is refused
# at once and leaves the folder alone.
PKG_NOW=$(cksum < "$REL/EasyVirtualAudio-$VERSION.pkg"); CAST_NOW=$(cksum < "$REL/appcast.xml")
lockf -k "$REL/.build-lock" sleep 60 &
holder=$!
sleep 1
if ! SPARKLE_PRIVATE_KEY_FILE="$T/private_ed_key" rehearse > "$T/build7.log" 2>&1 \
    && grep -q "another build is using" "$T/build7.log" && ! grep -q "^==> building" "$T/build7.log" \
    && [ "$(cksum < "$REL/EasyVirtualAudio-$VERSION.pkg")" = "$PKG_NOW" ] && [ "$(cksum < "$REL/appcast.xml")" = "$CAST_NOW" ]
then pass "a second build on the same release folder is refused"; else fail "a second build ran on a release folder in use (see $T/build7.log)"; fi
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null || true

# 8b. Another release folder but the same BUILD folder (a release and a rehearsal by default):
# refused too, so neither rebuilds the app the other is packaging.
mkdir -p "$T/shared-build" "$T/release2"
lockf -k "$T/shared-build/.release-lock" sleep 60 &
holder=$!
sleep 1
if ! BUILD="$T/shared-build" RELEASE_DIR="$T/release2" SPARKLE_PRIVATE_KEY_FILE="$T/private_ed_key" rehearse > "$T/build8.log" 2>&1 \
    && grep -q "another build is using" "$T/build8.log" && ! grep -q "^==> building" "$T/build8.log"
then pass "a second build on the same BUILD folder is refused"; else fail "a second build ran on a BUILD folder in use (see $T/build8.log)"; fi
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null || true

# 9. A tag that already names an earlier commit is refused before anything is built (the
# binaries would come from HEAD, GitHub's source archive from the tag). Run in a local clone.
git clone -q --no-hardlinks "$PWD" "$T/clone"
cp "$BUILD_SH" "$T/clone/build.sh"; cp "$(dirname "$BUILD_SH")/scripts/changelog-html.sh" "$T/clone/scripts/"
git -C "$T/clone" -c user.name=release-test -c user.email=release-test@example.invalid -c commit.gpgsign=false \
    commit -q --allow-empty -m "later commit" && git -C "$T/clone" tag "v$VERSION" HEAD~1
clone_build() { (cd "$T/clone" && BUILD="$T/clone-build" RELEASE_DIR="$T/clone-release" bash build.sh --release --unsigned-pkg --skip-notarize "$@"); }
if ! clone_build --tag "v$VERSION" > "$T/build9.log" 2>&1 && grep -q "points at" "$T/build9.log" && ! grep -q "^==> building" "$T/build9.log" \
    && ! (cd "$T/clone" && BUILD="$T/clone-build" RELEASE_DIR="$T/clone-release" bash build.sh --release) > "$T/build9b.log" 2>&1 \
    && grep -q "points at" "$T/build9b.log" && ! grep -q "^==> building" "$T/build9b.log"
then pass "a tag on an earlier commit is refused, named or not"; else fail "a release was built for a tag on another commit (see $T/build9.log, $T/build9b.log)"; fi
# A rehearsal without --tag may run on a later commit: it gets past the tag check (and stops at the
# next check here, a CACHE path with a space, so nothing is built).
if ! (cd "$T/clone" && CACHE="$T/a space" clone_build) > "$T/build9d.log" 2>&1 \
    && grep -q "CACHE must not contain spaces" "$T/build9d.log" && ! grep -q "points at" "$T/build9d.log"
then pass "a rehearsal on a later commit is not held to the tag"; else fail "a rehearsal was refused for the tag (see $T/build9d.log)"; fi
# A real release whose own folders lie inside the checkout (and hold an earlier run's files and
# its lock) is not refused for them. It gets past the check and stops at the held lock, so
# nothing is built or signed.
git -C "$T/clone" tag -d "v$VERSION" >/dev/null
git -C "$T/clone" add -A && git -C "$T/clone" -c user.name=release-test -c user.email=release-test@example.invalid \
    -c commit.gpgsign=false commit -q -m "the scripts under test"
mkdir -p "$T/clone/release" && echo earlier > "$T/clone/release/EasyVirtualAudio-0.9.0.pkg"
lockf -k "$T/clone/release/.build-lock" sleep 60 &
holder=$!
sleep 1
(cd "$T/clone" && BUILD="$T/clone-build" RELEASE_DIR="$T/clone/release" bash build.sh --release) > "$T/build9e.log" 2>&1
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null || true
if grep -q "another build is using" "$T/build9e.log" && ! grep -q "untracked files" "$T/build9e.log"
then pass "a real release may keep its own folders inside the checkout"; else fail "a real release was refused for its own output folder (see $T/build9e.log)"; fi
rm -rf "$T/clone/release"
# 9f. A release folder inside the checkout does not hide a changed tracked file in it.
echo "exit 0" >> "$T/clone/App/Info.plist.in"
if ! (cd "$T/clone" && BUILD="$T/clone-build" RELEASE_DIR="$T/clone/App" bash build.sh --release) > "$T/build9f.log" 2>&1 \
    && grep -q "uncommitted changes" "$T/build9f.log" && ! grep -q "^==> building" "$T/build9f.log"
then pass "a changed tracked file inside the release folder is refused"; else fail "a release folder hid a changed tracked file (see $T/build9f.log)"; fi
(cd "$T/clone" && git checkout -q -- App/Info.plist.in)
echo extra > "$T/clone/App/Resources/extra.txt"
if ! (cd "$T/clone" && BUILD="$T/clone-build" RELEASE_DIR="$T/clone-release" bash build.sh --release) > "$T/build9c.log" 2>&1 \
    && grep -q "untracked files" "$T/build9c.log" && ! grep -q "^==> building" "$T/build9c.log"
then pass "a real release with an untracked file is refused"; else fail "a real release was built with a file outside the commit (see $T/build9c.log)"; fi
# 9g. An ignored file in App/Resources (a Finder .DS_Store) would be copied into the app.
rm -f "$T/clone/App/Resources/extra.txt"; echo x > "$T/clone/App/Resources/.DS_Store"
if ! (cd "$T/clone" && BUILD="$T/clone-build" RELEASE_DIR="$T/clone-release" bash build.sh --release) > "$T/build9g.log" 2>&1 \
    && grep -q "ignored files in App/Resources" "$T/build9g.log" && ! grep -q "^==> building" "$T/build9g.log"
then pass "a real release with an ignored file in App/Resources is refused"; else fail "a real release would ship an ignored resource (see $T/build9g.log)"; fi
rm -f "$T/clone/App/Resources/.DS_Store"

# 10. publish only publishes with no arguments: a typo or --help never reaches gh.
mkdir -p "$T/gh-bin"; printf '#!/bin/sh\necho "gh $*" >> "%s/gh.log"; exit 1\n' "$T" > "$T/gh-bin/gh"; chmod +x "$T/gh-bin/gh"
if ! PATH="$T/gh-bin:$PATH" bash "$PUBLISH_SH" --dryrun > "$T/publish6.log" 2>&1 && grep -q "unknown arguments" "$T/publish6.log" \
    && PATH="$T/gh-bin:$PATH" bash "$PUBLISH_SH" --help > "$T/publish7.log" 2>&1 && grep -q -- "--dry-run" "$T/publish7.log" \
    && [ ! -e "$T/gh.log" ]
then pass "publish refuses unknown arguments and --help only prints usage"; else fail "publish treated --dryrun or --help as a live publish (see $T/publish6.log, $T/publish7.log)"; fi

# 11. A plain make on a BUILD folder a release holds stops before replacing anything there.
mkdir -p "$T/guarded"
lockf -k "$T/guarded/.release-lock" sleep 120 &
holder=$!
sleep 1
if ! make -f "$MAKEFILE" app BUILD="$T/guarded" > "$T/make11.log" 2>&1 && grep -q "a release build is using" "$T/make11.log" \
    && [ ! -e "$T/guarded/EasyVirtualAudio.app" ] && [ ! -e "$T/guarded/EasyVirtualAudio.driver" ]
then pass "a plain make waits out a release on its BUILD folder"; else fail "a plain make rebuilt a BUILD folder a release holds (see $T/make11.log)"; fi
if ! make -f "$MAKEFILE" clean BUILD="$T/guarded" SPM_SCRATCH="$T/guarded-spm" > "$T/clean11.log" 2>&1 \
    && grep -q "a release build is using" "$T/clean11.log" && [ -e "$T/guarded/.release-lock" ]
then pass "make clean leaves a BUILD folder a release holds alone"; else fail "make clean deleted a BUILD folder a release holds (see $T/clean11.log)"; fi
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null || true

# 12. The app in BUILD changes after the release built it (an ad hoc make without the key, which
# the lock can't stop if it started first): the release still packages the app it verified.
mkdir -p "$T/race-rel"
: > "$T/build12.log"
( until grep -q "^==> verifying signatures" "$T/build12.log"; do sleep 0.05; done
  plutil -remove SUPublicEDKey "$T/race/EasyVirtualAudio.app/Contents/Info.plist" ) &
watcher=$!
BUILD="$T/race" RELEASE_DIR="$T/race-rel" SPARKLE_PRIVATE_KEY_FILE="$T/private_ed_key" rehearse >> "$T/build12.log" 2>&1
rc12=$?
kill "$watcher" 2>/dev/null; wait "$watcher" 2>/dev/null || true
pkgutil --expand-full "$T/race-rel/EasyVirtualAudio-$VERSION.pkg" "$T/expanded12" >/dev/null 2>&1
if [ "$rc12" -eq 0 ] && ! /usr/libexec/PlistBuddy -c "Print :SUPublicEDKey" "$T/race/EasyVirtualAudio.app/Contents/Info.plist" >/dev/null 2>&1 \
    && [ "$(/usr/libexec/PlistBuddy -c "Print :SUPublicEDKey" "$T/expanded12/app.pkg/Payload/EasyVirtualAudio.app/Contents/Info.plist" 2>/dev/null)" = "$SPARKLE_PUBLIC_KEY" ] \
    && codesign --verify --deep --strict "$T/expanded12/app.pkg/Payload/EasyVirtualAudio.app" 2>/dev/null
then pass "a release packages the app it verified, whatever happens to BUILD meanwhile"; else fail "a change to BUILD's app reached or broke the release (rc $rc12, see $T/build12.log)"; tail -3 "$T/build12.log"; fi

# 13. The tag on GitHub names another commit than the one the app was built from: publish refuses;
# a dry run says so and goes on, also when the tag is not on GitHub yet. The release notes travel
# inside the appcast, with no web page to load.
if ! EVA_TEST_TAG_COMMIT=0123456789abcdef0123456789abcdef01234567 RELEASE_DIR="$T/race-rel" bash "$PUBLISH_SH" > "$T/publish8.log" 2>&1 \
    && grep -q "the app was built from" "$T/publish8.log" && ! grep -q "dry run" "$T/publish8.log" \
    && EVA_TEST_TAG_COMMIT=0123456789abcdef0123456789abcdef01234567 RELEASE_DIR="$T/race-rel" bash "$PUBLISH_SH" --dry-run > "$T/publish8b.log" 2>&1 \
    && grep -q "the app was built from" "$T/publish8b.log" && grep -q "a real run would stop here" "$T/publish8b.log" \
    && EVA_TEST_NO_TAG=1 RELEASE_DIR="$T/race-rel" bash "$PUBLISH_SH" --dry-run > "$T/publish8c.log" 2>&1 \
    && grep -q "could not read tag" "$T/publish8c.log" \
    && RELEASE_DIR="$T/race-rel" bash "$PUBLISH_SH" --dry-run > "$T/publish9.log" 2>&1 \
    && ! grep -q "<sparkle:releaseNotesLink" "$T/race-rel/appcast.xml" && grep -qF "<description><![CDATA[" "$T/race-rel/appcast.xml" \
    && grep -qF "<sparkle:fullReleaseNotesLink>https://github.com/S4kr0s/EasyVirtualAudio/releases<" "$T/race-rel/appcast.xml" \
    && grep -qF "$(scripts/changelog-html.sh "$VERSION" | head -1)" "$T/race-rel/appcast.xml"
then pass "publish refuses a GitHub tag on another commit; the notes are in the appcast"; else fail "publish accepted a tag on another commit, or the appcast links its notes (see $T/publish8.log, $T/publish9.log)"; fi

# 14. The notes are the named version's section only (1.0.1 is not 1.0.10), and a link keeps its
# whole text even when its address holds parentheses.
# Code is shown as written. The GitHub Release's Markdown notes come from the same section.
printf '# Changelog\n\n## 1.0.10\n\n- ten\n\n## [1.0.1] - 2026-12-01\n\n- See [the guide](https://example.test/A_(b)) now.\n- Keep `[a](b)` and `**c**` and `L & R`.\n- Use ``--flag`` and ``a ` b``.\n' > "$T/CHANGELOG-14.md"
if scripts/changelog-html.sh 1.0.1 "$T/CHANGELOG-14.md" > "$T/notes14.html" 2>&1 \
    && [ "$(cat "$T/notes14.html")" = "$(printf '<ul>\n<li>See the guide now.</li>\n<li>Keep <code>[a](b)</code> and <code>**c**</code> and <code>L &amp; R</code>.</li>\n<li>Use <code>--flag</code> and <code>a ` b</code>.</li>\n</ul>')" ] \
    && [ "$(scripts/changelog-html.sh --markdown 1.0.1 "$T/CHANGELOG-14.md" | grep -c .)" = 3 ] \
    && ! scripts/changelog-html.sh --markdown 1.0.1 "$T/CHANGELOG-14.md" | grep -q ten \
    && ! scripts/changelog-html.sh 1.0 "$T/CHANGELOG-14.md" > /dev/null 2>&1
then pass "the notes are the named version's, links keep their text"; else fail "the notes took another version's section or broke a link (see $T/notes14.html)"; fi

if [ "$failures" -eq 0 ]; then echo "release-test: all checks passed"; else echo "release-test: $failures failure(s)"; exit 1; fi
