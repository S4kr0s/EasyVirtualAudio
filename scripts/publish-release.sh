#!/bin/bash
# Publishes the release that `./build.sh --release` built: creates the GitHub Release for the tag
# v$(cat VERSION) (which must already exist on GitHub) with the .pkg and appcast.xml as assets.
# The Sparkle feed is releases/latest/download/appcast.xml, so the newest release serves it.
#
#   scripts/publish-release.sh            create the release (needs gh and GH_TOKEN or a gh login)
#   scripts/publish-release.sh --dry-run  check the files and print the gh command only
set -euo pipefail
cd "$(dirname "$0")/.."

DRY_RUN=0
# Only an empty argument list publishes; anything unknown (a typo like --dryrun) stops here.
case "$#:${1:-}" in
    0:) ;;
    1:--dry-run) DRY_RUN=1 ;;
    1:-h|1:--help) sed -n '2,7p' "$0"; exit 0 ;;
    *) echo "publish-release: unknown arguments: $* (use --dry-run or no arguments; see --help)" >&2; exit 2 ;;
esac

VERSION=$(tr -d '[:space:]' < VERSION)
TAG="v$VERSION"
RELEASE_DIR="${RELEASE_DIR:-${CACHE:-$HOME/Library/Caches/EasyVirtualAudio}/release}"
PKG="$RELEASE_DIR/EasyVirtualAudio-$VERSION.pkg"
APPCAST="$RELEASE_DIR/appcast.xml"

[ ! -d "$RELEASE_DIR/.replacing" ] ||
    { echo "publish-release: $RELEASE_DIR/.replacing exists (a build stopped while replacing the package and appcast); run ./build.sh --release again" >&2; exit 1; }
for f in "$PKG" "$APPCAST"; do
    [ -s "$f" ] || { echo "publish-release: missing $f (run ./build.sh --release first)" >&2; exit 1; }
done
# Everything below checks and uploads private copies, so a build that replaces the pair while
# this runs can't slip a package past the checks or split it from its appcast.
EXPANDED=$(mktemp -d "${TMPDIR:-/tmp}/eva-publish.XXXXXX")
trap 'rm -rf "$EXPANDED"' EXIT
mkdir "$EXPANDED/upload"
cp "$PKG" "$APPCAST" "$EXPANDED/upload/"
[ ! -d "$RELEASE_DIR/.replacing" ] ||
    { echo "publish-release: a build started replacing the package and appcast; run again once it is done" >&2; exit 1; }
PKG="$EXPANDED/upload/$(basename "$PKG")"
APPCAST="$EXPANDED/upload/$(basename "$APPCAST")"
grep -q "<sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>" "$APPCAST" ||
    { echo "publish-release: $APPCAST is not for $VERSION" >&2; exit 1; }
# The enclosure signature must verify against the SUPublicEDKey of the app inside this .pkg, and
# that key must be the expected one, so a build signed with another Sparkle key is never published.
BUILD=$(sed -n 's|.*<sparkle:version>\([0-9]*\)</sparkle:version>.*|\1|p' "$APPCAST" | head -1)
pkgutil --expand-full "$PKG" "$EXPANDED/pkg" >/dev/null
APP="$EXPANDED/pkg/app.pkg/Payload/EasyVirtualAudio.app"
# The trust anchor is the key installed apps already have, never the one inside this .pkg: the
# committed Sparkle/public_ed_key, else SPARKLE_PUBLIC_KEY (the release environment's variable).
# A key change therefore shows up as a diff to that file or variable.
KEY_FILE="${SPARKLE_PUBLIC_KEY_FILE:-Sparkle/public_ed_key}"
if [ -f "$KEY_FILE" ]; then
    EXPECTED_KEY=$(tr -d '[:space:]' < "$KEY_FILE")
else
    EXPECTED_KEY="${SPARKLE_PUBLIC_KEY:-}"
fi
[ -n "$EXPECTED_KEY" ] ||
    { echo "publish-release: no expected Sparkle key (commit Sparkle/public_ed_key or set SPARKLE_PUBLIC_KEY)" >&2; exit 1; }
APP_KEY=$(/usr/libexec/PlistBuddy -c "Print :SUPublicEDKey" "$APP/Contents/Info.plist" 2>/dev/null || true)
[ "$APP_KEY" = "$EXPECTED_KEY" ] ||
    { echo "publish-release: the app's SUPublicEDKey is not the expected key; installed apps would reject this update" >&2; exit 1; }
# GitHub's source archive comes from the tag on GitHub, the binaries from the commit the app was
# built from (DAFBuildCommit, the whole commit id): both must be the same commit.
# The tag is asked through gh, like the upload below: the same credentials and the same repository
# (GH_REPO or this checkout's). An annotated tag names a tag object; follow it to its commit.
# A dry run (before the tag is pushed, or without credentials) reports a problem and goes on.
tag_problem() {
    BUILT_COMMIT=$(/usr/libexec/PlistBuddy -c "Print :DAFBuildCommit" "$APP/Contents/Info.plist" 2>/dev/null || true)
    [[ "$BUILT_COMMIT" =~ ^[0-9a-f]{40}$ ]] || { echo "the app names no commit it was built from (DAFBuildCommit)"; return; }
    TAG_OBJECT=$(gh api "repos/{owner}/{repo}/git/ref/tags/$TAG" --jq '.object.type + " " + .object.sha' 2>/dev/null) ||
        { echo "could not read tag $TAG from GitHub; push it first"; return; }
    for _ in 1 2 3 4; do
        [ "${TAG_OBJECT%% *}" = tag ] || break
        TAG_OBJECT=$(gh api "repos/{owner}/{repo}/git/tags/${TAG_OBJECT#* }" --jq '.object.type + " " + .object.sha' 2>/dev/null) ||
            { echo "could not read tag $TAG from GitHub"; return; }
    done
    [ "${TAG_OBJECT%% *}" = commit ] || { echo "tag $TAG on GitHub names no commit"; return; }
    [ "${TAG_OBJECT#* }" = "$BUILT_COMMIT" ] ||
        echo "tag $TAG on GitHub points at $(cut -c1-12 <<<"${TAG_OBJECT#* }"), but the app was built from ${BUILT_COMMIT:0:12}"
}
TAG_PROBLEM=$(tag_problem)
if [ -n "$TAG_PROBLEM" ]; then
    echo "publish-release: $TAG_PROBLEM" >&2
    [ "$DRY_RUN" -eq 1 ] || exit 1
    echo "publish-release: (dry run) a real run would stop here" >&2
fi
swift scripts/verify-appcast.swift "$APPCAST" "$PKG" "$APP" "$VERSION" "$BUILD" ||
    { echo "publish-release: the appcast does not verify against the .pkg; not publishing" >&2; exit 1; }

# Only a Developer ID Installer signed, notarized and stapled .pkg goes out, never a rehearsal
# (--unsigned-pkg / --skip-notarize) build. --dry-run reports the problem instead of stopping.
TEAM_ID="${TEAM_ID:-J82ZL7RLSF}"
release_ready=1
if ! pkgutil --check-signature "$PKG" 2>/dev/null | grep -q "Developer ID Installer: .*($TEAM_ID)"; then
    echo "publish-release: $PKG is not signed with a Developer ID Installer identity of team $TEAM_ID" >&2
    release_ready=0
fi
if ! xcrun stapler validate "$PKG" >/dev/null 2>&1; then
    echo "publish-release: $PKG has no stapled notarization ticket" >&2
    release_ready=0
fi
if [ "$release_ready" -eq 0 ]; then
    [ "$DRY_RUN" -eq 1 ] || { echo "publish-release: not publishing a rehearsal build" >&2; exit 1; }
    echo "publish-release: (dry run) a real run would stop here" >&2
fi

# Release notes: this version's section of CHANGELOG.md, without its heading.
NOTES="$EXPANDED/notes.md"
scripts/changelog-html.sh --markdown "$VERSION" > "$NOTES" || true
[ -s "$NOTES" ] || { echo "publish-release: CHANGELOG.md has no section for $VERSION" >&2; exit 1; }

# Test hook (make release-test): a build replaces the release folder's package after the checks.
if [ "${EVA_PUBLISH_FAULT:-}" = after-verify ]; then echo rebuilt > "$RELEASE_DIR/$(basename "$PKG")"; fi

cmd=(gh release create "$TAG" "$PKG" "$APPCAST" --verify-tag --title "EasyVirtualAudio $VERSION"
     --notes-file "$NOTES")
if [ "$DRY_RUN" -eq 1 ]; then
    printf 'would run:'; printf ' %q' "${cmd[@]}"; echo
    for f in "$PKG" "$APPCAST"; do echo "upload: $(basename "$f") $(cksum < "$f")"; done
    echo "notes:"; cat "$NOTES"
else
    "${cmd[@]}"
fi
