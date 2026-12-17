#!/bin/bash
# Publishes the release built by `./build.sh --release` to GitHub Releases.
#   scripts/publish-release.sh            create the release (needs gh)
#   scripts/publish-release.sh --dry-run  verify files and print the gh command only
set -euo pipefail
cd "$(dirname "$0")/.."

die() { echo "publish-release: $*" >&2; exit 1; }
DRY_RUN=0
case "$#:${1:-}" in
    0:) ;;
    1:--dry-run) DRY_RUN=1 ;;
    1:-h|1:--help) sed -n '2,4p' "$0"; exit 0 ;;
    *) echo "publish-release: unknown arguments: $* (use --dry-run or no arguments; see --help)" >&2; exit 2 ;;
esac

VERSION=$(tr -d '[:space:]' < VERSION)
TAG="v$VERSION"
RELEASE_DIR="${RELEASE_DIR:-${CACHE:-$HOME/Library/Caches/EasyVirtualAudio}/release}"
PKG="$RELEASE_DIR/EasyVirtualAudio-$VERSION.pkg"
APPCAST="$RELEASE_DIR/appcast.xml"

[ ! -d "$RELEASE_DIR/.replacing" ] || die "$RELEASE_DIR/.replacing exists (interrupted swap); run ./build.sh --release again"
for f in "$PKG" "$APPCAST"; do [ -s "$f" ] || die "missing $f (run ./build.sh --release first)"; done

EXPANDED=$(mktemp -d "${TMPDIR:-/tmp}/eva-publish.XXXXXX")
trap 'rm -rf "$EXPANDED"' EXIT
mkdir "$EXPANDED/upload"
cp "$PKG" "$APPCAST" "$EXPANDED/upload/"
[ ! -d "$RELEASE_DIR/.replacing" ] || die "a build started replacing the package and appcast; retry once done"
PKG="$EXPANDED/upload/$(basename "$PKG")"
APPCAST="$EXPANDED/upload/$(basename "$APPCAST")"
grep -q "<sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>" "$APPCAST" || die "$APPCAST is not for $VERSION"

BUILD=$(sed -n 's|.*<sparkle:version>\([0-9]*\)</sparkle:version>.*|\1|p' "$APPCAST" | head -1)
pkgutil --expand-full "$PKG" "$EXPANDED/pkg" >/dev/null
APP="$EXPANDED/pkg/app.pkg/Payload/EasyVirtualAudio.app"

KEY_FILE="${SPARKLE_PUBLIC_KEY_FILE:-Sparkle/public_ed_key}"
EXPECTED_KEY=$([ -f "$KEY_FILE" ] && tr -d '[:space:]' < "$KEY_FILE" || printf '%s' "${SPARKLE_PUBLIC_KEY:-}")
[ -n "$EXPECTED_KEY" ] || die "no expected Sparkle key (commit Sparkle/public_ed_key or set SPARKLE_PUBLIC_KEY)"
APP_KEY=$(/usr/libexec/PlistBuddy -c "Print :SUPublicEDKey" "$APP/Contents/Info.plist" 2>/dev/null || true)
[ "$APP_KEY" = "$EXPECTED_KEY" ] || die "the app's SUPublicEDKey is not the expected key; installed apps would reject this update"

tag_problem() {
    BUILT_COMMIT=$(/usr/libexec/PlistBuddy -c "Print :DAFBuildCommit" "$APP/Contents/Info.plist" 2>/dev/null || true)
    [[ "$BUILT_COMMIT" =~ ^[0-9a-f]{40}$ ]] || { echo "the app names no commit it was built from (DAFBuildCommit)"; return; }
    TAG_OBJECT=$(gh api "repos/{owner}/{repo}/git/ref/tags/$TAG" --jq '.object.type + " " + .object.sha' 2>/dev/null) || { echo "could not read tag $TAG from GitHub; push it first"; return; }
    for _ in 1 2 3 4; do
        [ "${TAG_OBJECT%% *}" = tag ] || break
        TAG_OBJECT=$(gh api "repos/{owner}/{repo}/git/tags/${TAG_OBJECT#* }" --jq '.object.type + " " + .object.sha' 2>/dev/null) || { echo "could not read tag $TAG from GitHub"; return; }
    done
    [ "${TAG_OBJECT%% *}" = commit ] || { echo "tag $TAG on GitHub names no commit"; return; }
    [ "${TAG_OBJECT#* }" = "$BUILT_COMMIT" ] || echo "tag $TAG on GitHub points at $(cut -c1-12 <<<"${TAG_OBJECT#* }"), but the app was built from ${BUILT_COMMIT:0:12}"
}
TAG_PROBLEM=$(tag_problem)
if [ -n "$TAG_PROBLEM" ]; then
    echo "publish-release: $TAG_PROBLEM" >&2
    [ "$DRY_RUN" -eq 1 ] || exit 1
    echo "publish-release: (dry run) a real run would stop here" >&2
fi

swift scripts/verify-appcast.swift "$APPCAST" "$PKG" "$APP" "$VERSION" "$BUILD" || die "the appcast does not verify against the .pkg"

TEAM_ID="${TEAM_ID:-J82ZL7RLSF}"
release_ready=1
pkgutil --check-signature "$PKG" 2>/dev/null | grep -q "Developer ID Installer: .*($TEAM_ID)" || { echo "publish-release: $PKG is not signed with a Developer ID Installer identity of team $TEAM_ID" >&2; release_ready=0; }
xcrun stapler validate "$PKG" >/dev/null 2>&1 || { echo "publish-release: $PKG has no stapled notarization ticket" >&2; release_ready=0; }
if [ "$release_ready" -eq 0 ]; then
    [ "$DRY_RUN" -eq 1 ] || die "not publishing a rehearsal build"
    echo "publish-release: (dry run) a real run would stop here" >&2
fi

NOTES="$EXPANDED/notes.md"
scripts/changelog-html.sh --markdown "$VERSION" > "$NOTES" || true
[ -s "$NOTES" ] || die "CHANGELOG.md has no section for $VERSION"

[ "${EVA_PUBLISH_FAULT:-}" = after-verify ] && echo rebuilt > "$RELEASE_DIR/$(basename "$PKG")"

cmd=(gh release create "$TAG" "$PKG" "$APPCAST" --verify-tag --title "EasyVirtualAudio $VERSION" --notes-file "$NOTES")
if [ "$DRY_RUN" -eq 1 ]; then
    printf 'would run:'; printf ' %q' "${cmd[@]}"; echo
    for f in "$PKG" "$APPCAST"; do echo "upload: $(basename "$f") $(cksum < "$f")"; done
    echo "notes:"; cat "$NOTES"
else
    "${cmd[@]}"
fi
