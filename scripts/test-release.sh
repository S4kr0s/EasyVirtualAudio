#!/bin/bash
# Release rehearsal checks with throwaway Sparkle keys (make release-test).
set -u
cd "$(dirname "$0")/.."
BUILD_SH="${BUILD_SH:-./build.sh}" PUBLISH_SH="${PUBLISH_SH:-scripts/publish-release.sh}" MAKEFILE="${MAKEFILE:-Makefile}"
VERSION=$(tr -d '[:space:]' < VERSION) T=$(mktemp -d "${TMPDIR:-/tmp}/eva-release-test.XXXXXX") failures=0
trap 'rm -rf "$T"' EXIT
assert() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; failures=$((failures + 1)); fi; }
with_lock() { local f="$1"; shift; lockf -k "$f" sleep 120 & local h=$!; sleep 1; eval "$@"; local r=$?; kill "$h" 2>/dev/null; wait "$h" 2>/dev/null || true; return "$r"; }

openssl genpkey -algorithm ed25519 -out "$T/key.pem" 2>/dev/null
openssl pkey -in "$T/key.pem" -outform DER | tail -c 32 | base64 > "$T/private_ed_key"
openssl pkey -in "$T/key.pem" -pubout -outform DER | tail -c 32 | base64 > "$T/public_ed_key"
openssl rand 32 | base64 > "$T/other_public_ed_key"; echo garbage > "$T/bad_private_key"

CACHE_DIR="${CACHE:-$HOME/Library/Caches/EasyVirtualAudio}" CACHE_SPM="${SPM_SCRATCH:-$CACHE_DIR/spm}" REL="$T/release"
mkdir -p "$REL" "$T/bin"; echo older > "$REL/EasyVirtualAudio-0.9.0.pkg"; echo keep > "$REL/unrelated.txt"
echo previous > "$REL/EasyVirtualAudio-$VERSION.pkg"; echo previous > "$REL/appcast.xml"
cat > "$T/bin/gh" <<SHIM
#!/bin/sh
if [ "\$1" = api ]; then
    [ -z "\${EVA_TEST_NO_TAG:-}" ] || exit 1
    case "\$2" in */git/ref/tags/*) echo "tag 1111111111111111111111111111111111111111" ;; *) echo "commit \${EVA_TEST_TAG_COMMIT:-\$(git rev-parse HEAD)}" ;; esac; exit 0
fi
echo "\$@" >> "$T/gh-calls"
SHIM
# Nothing here may reach Apple: a refusal check that stops refusing must not start a notarization.
printf '#!/bin/sh\n[ "$1" = notarytool ] && { echo "release-test: notarytool is blocked" >&2; exit 1; }\nexec /usr/bin/xcrun "$@"\n' > "$T/bin/xcrun"
chmod +x "$T/bin/gh" "$T/bin/xcrun"; unset SPARKLE_PRIVATE_KEY SPARKLE_PUBLIC_KEY
export RELEASE_DIR="$REL" SPARKLE_PUBLIC_KEY_FILE="$T/public_ed_key" PATH="$T/bin:$PATH" SPARKLE_PUBLIC_KEY="$(cat "$T/public_ed_key")"
rehearse() { bash "$BUILD_SH" --release --unsigned-pkg --skip-notarize --tag "v$VERSION"; }

assert "a build that fails signing the appcast keeps the previous package and appcast" \
    '! SPM_SCRATCH="$(dirname "$CACHE_SPM")/./spm" SPARKLE_PRIVATE_KEY_FILE="$T/bad_private_key" rehearse > "$T/b1.log" 2>&1 && grep -q "^==> writing appcast.xml" "$T/b1.log" && grep -q "sign_update could not sign the package" "$T/b1.log" && grep -qF "sign_update: $(dirname "$CACHE_SPM")/./spm/" "$T/b1.log" && [ "$(cat "$REL/EasyVirtualAudio-$VERSION.pkg")" = previous ] && [ "$(cat "$REL/appcast.xml")" = previous ]'

mkdir -p "$T/other-release/.pkg-work" "$CACHE_DIR/pkg-work" "$T/bld/obj"
echo busy > "$T/other-release/.pkg-work/inputs"; echo busy > "$CACHE_DIR/pkg-work/eva-release-test-$$"; echo stale > "$T/bld/obj/stale-object"
assert "a build keeps older packages, other files and other builds' work" \
    'BUILD="$T/bld" SPARKLE_PRIVATE_KEY_FILE="$T/private_ed_key" rehearse > "$T/b2.log" 2>&1 && [ ! -e "$T/bld/obj/stale-object" ] && [ -e "$T/other-release/.pkg-work/inputs" ] && [ -e "$CACHE_DIR/pkg-work/eva-release-test-$$" ] && [ ! -e "$REL/.pkg-work" ] && [ ! -e "$REL/.app-work" ] && [ "$(cat "$REL/EasyVirtualAudio-0.9.0.pkg")" = older ] && [ "$(cat "$REL/unrelated.txt")" = keep ] && [ "$(cat "$REL/EasyVirtualAudio-$VERSION.pkg")" != previous ] && grep -q "<sparkle:shortVersionString>$VERSION<" "$REL/appcast.xml"'
rm -f "$CACHE_DIR/pkg-work/eva-release-test-$$"; rmdir "$CACHE_DIR/pkg-work" 2>/dev/null || true

pkgutil --expand-full "$REL/EasyVirtualAudio-$VERSION.pkg" "$T/expanded" >/dev/null 2>&1
built=$(/usr/libexec/PlistBuddy -c "Print :DAFBuildID" "$T/bld/EasyVirtualAudio.app/Contents/Info.plist" 2>/dev/null)
packaged=$(/usr/libexec/PlistBuddy -c "Print :DAFBuildID" "$T/expanded/app.pkg/Payload/EasyVirtualAudio.app/Contents/Info.plist" 2>/dev/null)
assert "the package holds the app built in BUILD" '[ -n "$built" ] && [ "$built" = "$packaged" ]'
assert "the driver is signed again when the signing identity changes" 'make -s driver BUILD="$T/bld" > "$T/driver.log" 2>&1 && codesign -dv "$T/bld/EasyVirtualAudio.driver" 2>&1 | grep -q "Signature=adhoc"'

PKG_SUM=$(cksum < "$REL/EasyVirtualAudio-$VERSION.pkg") CAST_SUM=$(cksum < "$REL/appcast.xml")
mkdir -p "$T/signed-bin" "$T/stapled-bin"
printf '#!/bin/sh\n[ "$1" = --check-signature ] && { echo "   1. Developer ID Installer: Test (${TEAM_ID:-J82ZL7RLSF})"; exit 0; }\nexec /usr/sbin/pkgutil "$@"\n' > "$T/signed-bin/pkgutil"
printf '#!/bin/sh\n[ "$1" = stapler ] && exit 0\nexec /usr/bin/xcrun "$@"\n' > "$T/stapled-bin/xcrun"
chmod +x "$T/signed-bin/pkgutil" "$T/stapled-bin/xcrun"

assert "publish refuses a signed package without a stapled ticket" '! PATH="$T/signed-bin:$PATH" bash "$PUBLISH_SH" > "$T/p1a.log" 2>&1 && grep -q "no stapled notarization ticket" "$T/p1a.log" && ! grep -q "not signed with" "$T/p1a.log" && [ ! -e "$T/gh-calls" ]'
assert "publish refuses a stapled package without an Installer signature" '! PATH="$T/stapled-bin:$PATH" bash "$PUBLISH_SH" > "$T/p1b.log" 2>&1 && grep -q "not signed with" "$T/p1b.log" && ! grep -q "no stapled notarization ticket" "$T/p1b.log" && [ ! -e "$T/gh-calls" ]'
assert "publish refuses an app with an unexpected Sparkle key" '! SPARKLE_PUBLIC_KEY_FILE="$T/other_public_ed_key" bash "$PUBLISH_SH" --dry-run > "$T/p2.log" 2>&1 && grep -q "not the expected key" "$T/p2.log"'
assert "publish dry run passes with the expected key" 'bash "$PUBLISH_SH" --dry-run > "$T/p3.log" 2>&1 && grep -q "would run:" "$T/p3.log"'

cp "$REL/EasyVirtualAudio-$VERSION.pkg" "$T/verified.pkg"
assert "publish uploads the package it verified" 'EVA_PUBLISH_FAULT=after-verify bash "$PUBLISH_SH" --dry-run > "$T/p3b.log" 2>&1 && grep -qF "upload: EasyVirtualAudio-$VERSION.pkg $(cksum < "$T/verified.pkg")" "$T/p3b.log"'
cp "$T/verified.pkg" "$REL/EasyVirtualAudio-$VERSION.pkg"

assert "publish refuses a half-replaced package and appcast" '! EVA_RELEASE_FAULT="after-EasyVirtualAudio-$VERSION.pkg" SPARKLE_PRIVATE_KEY_FILE="$T/private_ed_key" rehearse > "$T/b3.log" 2>&1 && [ "$(cksum < "$REL/EasyVirtualAudio-$VERSION.pkg")" != "$PKG_SUM" ] && ! bash "$PUBLISH_SH" --dry-run > "$T/p4.log" 2>&1 && grep -q "\.replacing exists" "$T/p4.log"'
assert "a restore stopped half-way keeps its backup" '! EVA_RELEASE_FAULT="restored-EasyVirtualAudio-$VERSION.pkg" SPARKLE_PRIVATE_KEY_FILE="$T/bad_private_key" rehearse > "$T/b4a.log" 2>&1 && [ "$(cksum < "$REL/EasyVirtualAudio-$VERSION.pkg")" = "$PKG_SUM" ] && [ -d "$REL/.replacing" ]'
assert "the next build restores the previous package and appcast" '! SPARKLE_PRIVATE_KEY_FILE="$T/bad_private_key" rehearse > "$T/b4.log" 2>&1 && [ "$(cksum < "$REL/EasyVirtualAudio-$VERSION.pkg")" = "$PKG_SUM" ] && [ "$(cksum < "$REL/appcast.xml")" = "$CAST_SUM" ] && [ ! -e "$REL/.replacing" ] && bash "$PUBLISH_SH" --dry-run > "$T/p5.log" 2>&1'

if ! EVA_RELEASE_FAULT=cleanup SPARKLE_PRIVATE_KEY_FILE="$T/private_ed_key" rehearse > "$T/b5.log" 2>&1 && grep -q "fault injected while deleting" "$T/b5.log"; then
    NP=$(cksum < "$REL/EasyVirtualAudio-$VERSION.pkg") NC=$(cksum < "$REL/appcast.xml")
    assert "a stopped backup cleanup keeps the new package and appcast" '! SPARKLE_PRIVATE_KEY_FILE="$T/bad_private_key" rehearse > "$T/b6.log" 2>&1 && [ "$(cksum < "$REL/EasyVirtualAudio-$VERSION.pkg" 2>/dev/null)" = "$NP" ] && [ "$(cksum < "$REL/appcast.xml")" = "$NC" ] && [ ! -e "$REL/.replacing" ]'
else echo "FAIL the cleanup fault was not reached"; failures=$((failures + 1)); fi

PN=$(cksum < "$REL/EasyVirtualAudio-$VERSION.pkg") CN=$(cksum < "$REL/appcast.xml")
assert "a second build on the same release folder is refused" 'with_lock "$REL/.build-lock" "! SPARKLE_PRIVATE_KEY_FILE=\"$T/private_ed_key\" rehearse > \"$T/b7.log\" 2>&1 && grep -q \"another build is using\" \"$T/b7.log\" && ! grep -q \"^==> building\" \"$T/b7.log\" && [ \"\$(cksum < \"$REL/EasyVirtualAudio-$VERSION.pkg\")\" = \"$PN\" ] && [ \"\$(cksum < \"$REL/appcast.xml\")\" = \"$CN\" ]"'
mkdir -p "$T/shared-build" "$T/release2"
assert "a second build on the same BUILD folder is refused" 'with_lock "$T/shared-build/.release-lock" "! BUILD=\"$T/shared-build\" RELEASE_DIR=\"$T/release2\" SPARKLE_PRIVATE_KEY_FILE=\"$T/private_ed_key\" rehearse > \"$T/b8.log\" 2>&1 && grep -q \"another build is using\" \"$T/b8.log\" && ! grep -q \"^==> building\" \"$T/b8.log\""'

git clone -q --no-hardlinks "$PWD" "$T/clone"
cp "$BUILD_SH" "$T/clone/build.sh"; cp "$(dirname "$BUILD_SH")/scripts/changelog-html.sh" "$T/clone/scripts/"
git -C "$T/clone" -c user.name=release-test -c user.email=release-test@example.invalid -c commit.gpgsign=false commit -q --allow-empty -m "later" && git -C "$T/clone" tag "v$VERSION" HEAD~1
cb() { (cd "$T/clone" && BUILD="$T/clone-build" RELEASE_DIR="$T/clone-release" bash build.sh --release --unsigned-pkg --skip-notarize "$@"); }
assert "a tag on an earlier commit is refused, named or not" '! cb --tag "v$VERSION" > "$T/b9.log" 2>&1 && grep -q "points at" "$T/b9.log" && ! grep -q "^==> building" "$T/b9.log" && ! (cd "$T/clone" && BUILD="$T/clone-build" RELEASE_DIR="$T/clone-release" bash build.sh --release) > "$T/b9b.log" 2>&1 && grep -q "points at" "$T/b9b.log" && ! grep -q "^==> building" "$T/b9b.log"'
assert "a rehearsal on a later commit is not held to the tag" '! (cd "$T/clone" && CACHE="$T/a space" cb) > "$T/b9d.log" 2>&1 && grep -q "CACHE must not contain spaces" "$T/b9d.log" && ! grep -q "points at" "$T/b9d.log"'

git -C "$T/clone" tag -d "v$VERSION" >/dev/null
git -C "$T/clone" add -A && git -C "$T/clone" -c user.name=release-test -c user.email=release-test@example.invalid -c commit.gpgsign=false commit -q -m "scripts"
mkdir -p "$T/clone/release" && echo earlier > "$T/clone/release/EasyVirtualAudio-0.9.0.pkg"
assert "a real release may keep its own folders inside the checkout" 'with_lock "$T/clone/release/.build-lock" "(cd \"$T/clone\" && BUILD=\"$T/clone-build\" RELEASE_DIR=\"$T/clone/release\" bash build.sh --release) > \"$T/b9e.log\" 2>&1; grep -q \"another build is using\" \"$T/b9e.log\" && ! grep -q \"untracked files\" \"$T/b9e.log\""'
rm -rf "$T/clone/release"; echo "exit 0" >> "$T/clone/App/Info.plist.in"
assert "a changed tracked file inside the release folder is refused" '! (cd "$T/clone" && BUILD="$T/clone-build" RELEASE_DIR="$T/clone/App" bash build.sh --release) > "$T/b9f.log" 2>&1 && grep -q "uncommitted changes" "$T/b9f.log" && ! grep -q "^==> building" "$T/b9f.log"'
git -C "$T/clone" checkout -q -- App/Info.plist.in; echo extra > "$T/clone/App/Resources/extra.txt"
assert "a real release with an untracked file is refused" '! (cd "$T/clone" && BUILD="$T/clone-build" RELEASE_DIR="$T/clone-release" bash build.sh --release) > "$T/b9c.log" 2>&1 && grep -q "untracked files" "$T/b9c.log" && ! grep -q "^==> building" "$T/b9c.log"'
rm -f "$T/clone/App/Resources/extra.txt"; echo x > "$T/clone/App/Resources/.DS_Store"
assert "a real release with an ignored file in App/Resources is refused" '! (cd "$T/clone" && BUILD="$T/clone-build" RELEASE_DIR="$T/clone-release" bash build.sh --release) > "$T/b9g.log" 2>&1 && grep -q "ignored files in App/Resources" "$T/b9g.log" && ! grep -q "^==> building" "$T/b9g.log"'
rm -f "$T/clone/App/Resources/.DS_Store"

mkdir -p "$T/gh-bin"; printf '#!/bin/sh\necho "gh $*" >> "%s/gh.log"; exit 1\n' "$T" > "$T/gh-bin/gh"; chmod +x "$T/gh-bin/gh"
assert "publish refuses unknown arguments and --help only prints usage" '! PATH="$T/gh-bin:$PATH" bash "$PUBLISH_SH" --dryrun > "$T/p6.log" 2>&1 && grep -q "unknown arguments" "$T/p6.log" && PATH="$T/gh-bin:$PATH" bash "$PUBLISH_SH" --help > "$T/p7.log" 2>&1 && grep -q -- "--dry-run" "$T/p7.log" && [ ! -e "$T/gh.log" ]'

mkdir -p "$T/guarded"
with_lock "$T/guarded/.release-lock" '
    assert "a plain make waits out a release on its BUILD folder" "! make -f \"$MAKEFILE\" app BUILD=\"$T/guarded\" > \"$T/m11.log\" 2>&1 && grep -q \"a release build is using\" \"$T/m11.log\" && [ ! -e \"$T/guarded/EasyVirtualAudio.app\" ] && [ ! -e \"$T/guarded/EasyVirtualAudio.driver\" ]"
    assert "make clean leaves a BUILD folder a release holds alone" "! make -f \"$MAKEFILE\" clean BUILD=\"$T/guarded\" SPM_SCRATCH=\"$T/guarded-spm\" > \"$T/c11.log\" 2>&1 && grep -q \"a release build is using\" \"$T/c11.log\" && [ -e \"$T/guarded/.release-lock\" ]"
'

mkdir -p "$T/race-rel"; : > "$T/b12.log"
( until grep -q "^==> verifying signatures" "$T/b12.log"; do sleep 0.05; done; plutil -remove SUPublicEDKey "$T/race/EasyVirtualAudio.app/Contents/Info.plist" ) & w=$!
BUILD="$T/race" RELEASE_DIR="$T/race-rel" SPARKLE_PRIVATE_KEY_FILE="$T/private_ed_key" rehearse >> "$T/b12.log" 2>&1; rc12=$?
kill "$w" 2>/dev/null; wait "$w" 2>/dev/null || true
pkgutil --expand-full "$T/race-rel/EasyVirtualAudio-$VERSION.pkg" "$T/expanded12" >/dev/null 2>&1
assert "a release packages the app it verified, whatever happens to BUILD meanwhile" \
    '[ "$rc12" -eq 0 ] && ! /usr/libexec/PlistBuddy -c "Print :SUPublicEDKey" "$T/race/EasyVirtualAudio.app/Contents/Info.plist" >/dev/null 2>&1 && [ "$(/usr/libexec/PlistBuddy -c "Print :SUPublicEDKey" "$T/expanded12/app.pkg/Payload/EasyVirtualAudio.app/Contents/Info.plist" 2>/dev/null)" = "$SPARKLE_PUBLIC_KEY" ] && codesign --verify --deep --strict "$T/expanded12/app.pkg/Payload/EasyVirtualAudio.app" 2>/dev/null'

assert "publish refuses a GitHub tag on another commit; the notes are in the appcast" \
    '! EVA_TEST_TAG_COMMIT=0123456789abcdef0123456789abcdef01234567 RELEASE_DIR="$T/race-rel" bash "$PUBLISH_SH" > "$T/p8.log" 2>&1 && grep -q "the app was built from" "$T/p8.log" && ! grep -q "dry run" "$T/p8.log" && EVA_TEST_TAG_COMMIT=0123456789abcdef0123456789abcdef01234567 RELEASE_DIR="$T/race-rel" bash "$PUBLISH_SH" --dry-run > "$T/p8b.log" 2>&1 && grep -q "the app was built from" "$T/p8b.log" && grep -q "a real run would stop here" "$T/p8b.log" && EVA_TEST_NO_TAG=1 RELEASE_DIR="$T/race-rel" bash "$PUBLISH_SH" --dry-run > "$T/p8c.log" 2>&1 && grep -q "could not read tag" "$T/p8c.log" && RELEASE_DIR="$T/race-rel" bash "$PUBLISH_SH" --dry-run > "$T/p9.log" 2>&1 && ! grep -q "<sparkle:releaseNotesLink" "$T/race-rel/appcast.xml" && grep -qF "<description><![CDATA[" "$T/race-rel/appcast.xml" && grep -qF "<sparkle:fullReleaseNotesLink>https://github.com/S4kr0s/EasyVirtualAudio/releases<" "$T/race-rel/appcast.xml" && grep -qF "$(scripts/changelog-html.sh "$VERSION" | head -1)" "$T/race-rel/appcast.xml"'

printf '# Changelog\n\n## 1.0.10\n\n- ten\n\n## [1.0.1] - 2026-12-01\n\n- See [the guide](https://example.test/A_(b)) now.\n- Keep `[a](b)` and `**c**` and `L & R`.\n- Use ``--flag`` and ``a ` b``.\n' > "$T/CHANGELOG-14.md"
assert "the notes are the named version's, links keep their text" \
    'scripts/changelog-html.sh 1.0.1 "$T/CHANGELOG-14.md" > "$T/n14.html" 2>&1 && [ "$(cat "$T/n14.html")" = "$(printf "<ul>\n<li>See the guide now.</li>\n<li>Keep <code>[a](b)</code> and <code>**c**</code> and <code>L &amp; R</code>.</li>\n<li>Use <code>--flag</code> and <code>a \` b</code>.</li>\n</ul>")" ] && [ "$(scripts/changelog-html.sh --markdown 1.0.1 "$T/CHANGELOG-14.md" | grep -c .)" = 3 ] && ! scripts/changelog-html.sh --markdown 1.0.1 "$T/CHANGELOG-14.md" | grep -q ten && ! scripts/changelog-html.sh 1.0 "$T/CHANGELOG-14.md" > /dev/null 2>&1'

[ "$failures" -eq 0 ] && echo "release-test: all checks passed" || { echo "release-test: $failures failure(s)"; exit 1; }
