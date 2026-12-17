#!/bin/bash
# EasyVirtualAudio build entry point.
#   ./build.sh                 dev build (ad hoc signed), same as `make`
#   ./build.sh --release       signed, notarized .pkg + appcast.xml in $RELEASE_DIR
#   Options: --tag vX.Y.Z | --unsigned-pkg | --skip-notarize (see docs/RELEASING.md)
set -euo pipefail
cd "$(dirname "$0")"

die() { echo "build.sh: $*" >&2; exit 1; }
step() { echo "==> $*"; }

RELEASE=0 UNSIGNED_PKG=0 SKIP_NOTARIZE=0 TAG="" ARGS=("$@")
while [ $# -gt 0 ]; do
    case "$1" in
        --release) RELEASE=1 ;;
        --unsigned-pkg) UNSIGNED_PKG=1 ;;
        --skip-notarize) SKIP_NOTARIZE=1 ;;
        --tag) TAG="${2:?--tag needs a value}"; shift ;;
        --tag=*) TAG="${1#--tag=}" ;;
        -h|--help) sed -n '2,5p' "$0"; exit 0 ;;
        *) die "unknown option: $1 (see --help)" ;;
    esac
    shift
done

VERSION=$(tr -d '[:space:]' < VERSION)
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "VERSION must be X.Y.Z, found '$VERSION'"
[ "$RELEASE" -eq 0 ] || scripts/changelog-html.sh "$VERSION" >/dev/null 2>&1 || die "CHANGELOG.md has no section for $VERSION"
[ -z "$TAG" ] || [ "$TAG" = "v$VERSION" ] || die "tag $TAG does not match VERSION ($VERSION); expected v$VERSION"

REAL_RELEASE=0; [ "$RELEASE$UNSIGNED_PKG$SKIP_NOTARIZE" = 100 ] && REAL_RELEASE=1
RELEASE_TAG="${TAG:-v$VERSION}"
if { [ -n "$TAG" ] || [ "$REAL_RELEASE" -eq 1 ]; } && TAGGED=$(git rev-parse -q --verify "refs/tags/$RELEASE_TAG^{commit}"); then
    [ "$TAGGED" = "$(git rev-parse HEAD)" ] || die "tag $RELEASE_TAG points at ${TAGGED:0:12}, not at HEAD ($(git rev-parse --short=12 HEAD))"
fi
if [ "$RELEASE" -eq 0 ]; then
    [ "$UNSIGNED_PKG$SKIP_NOTARIZE" = "00" ] || die "--unsigned-pkg and --skip-notarize need --release"
    exec make
fi

TEAM_ID="${TEAM_ID:-J82ZL7RLSF}"
REQUIREMENT="=anchor apple generic and certificate leaf[subject.OU] = \"$TEAM_ID\""
CACHE="${CACHE:-$HOME/Library/Caches/EasyVirtualAudio}"
BUILD="${BUILD:-$CACHE/build}"
SPM_SCRATCH="${SPM_SCRATCH:-$CACHE/spm}"
for var in CACHE BUILD SPM_SCRATCH; do
    case "${!var}" in *[[:space:]]*) die "$var must not contain spaces (make splits paths on them): ${!var}" ;; esac
done
RELEASE_DIR="${RELEASE_DIR:-$CACHE/$([ "$UNSIGNED_PKG$SKIP_NOTARIZE" = "00" ] && echo release || echo release-rehearsal)}"

if [ "$REAL_RELEASE" -eq 1 ]; then
    ROOT=$(git rev-parse --show-toplevel) && ROOT=$(cd "$ROOT" && pwd -P) || die "not in a git checkout"
    OWN=()
    for dir in "$RELEASE_DIR" "$BUILD" "$CACHE" "$SPM_SCRATCH"; do
        real=$(cd "$dir" 2>/dev/null && pwd -P) || continue
        case "$real/" in "$ROOT/"?*) OWN+=(":(exclude)${real#"$ROOT"/}") ;; esac
    done
    [ -z "$(git -C "$ROOT" status --porcelain --untracked-files=no)" ] &&
        [ -z "$(git -C "$ROOT" ls-files --others --exclude-standard -- . ${OWN[@]+"${OWN[@]}"})" ] ||
        die "uncommitted changes or untracked files; a release is built from a commit"
    [ -z "$(git -C "$ROOT" ls-files --others --ignored --exclude-standard -- App/Resources)" ] ||
        die "ignored files in App/Resources would be copied into the app; remove them"
fi

if [ "${EVA_RELEASE_LOCKED:-}" != "$RELEASE_DIR" ]; then
    mkdir -p "$RELEASE_DIR" "$BUILD"
    rc=0
    EVA_RELEASE_LOCKED="$RELEASE_DIR" lockf -s -t 0 "$RELEASE_DIR/.build-lock" \
        lockf -s -t 0 "$BUILD/.release-lock" bash "$PWD/$(basename "$0")" ${ARGS[@]+"${ARGS[@]}"} || rc=$?
    [ "$rc" -ne 75 ] || die "another build is using $RELEASE_DIR or $BUILD"
    exit "$rc"
fi

resolve_identity() {
    local kind="$1" override="$2" policy="$3" variable="$4" matches count
    if [ -n "$override" ]; then
        case "$override" in "$kind: "*"($TEAM_ID)") ;; *) die "$variable must be a '$kind' identity of team $TEAM_ID, not '$override'" ;; esac
        security find-identity -v -p "$policy" | grep -qF "\"$override\"" || die "identity '$override' is not in the keychain"
        echo "$override"; return
    fi
    matches=$(security find-identity -v -p "$policy" | sed -n "s/.*\"\($kind: .*($TEAM_ID)\)\"/\1/p" | sort -u)
    count=$(printf '%s' "$matches" | grep -c . || true)
    [ "$count" -eq 1 ] || die "$([ "$count" -eq 0 ] && echo "no '$kind' identity for team $TEAM_ID in keychain" || echo "several '$kind' identities found; set $variable:"$'\n'"$matches")"
    echo "$matches"
}

APP_IDENTITY=$(resolve_identity "Developer ID Application" "${DEVELOPER_ID_APPLICATION:-}" codesigning DEVELOPER_ID_APPLICATION)
PUBLIC_KEY="${SPARKLE_PUBLIC_KEY:-}"
KEY_FILE="${SPARKLE_PUBLIC_KEY_FILE:-Sparkle/public_ed_key}"
if [ -f "$KEY_FILE" ]; then
    COMMITTED_KEY=$(tr -d '[:space:]' < "$KEY_FILE")
    [ -z "$PUBLIC_KEY" ] || [ "$PUBLIC_KEY" = "$COMMITTED_KEY" ] || die "SPARKLE_PUBLIC_KEY differs from $KEY_FILE"
    PUBLIC_KEY="$COMMITTED_KEY"
fi
[ -n "$PUBLIC_KEY" ] || die "no Sparkle public key: set SPARKLE_PUBLIC_KEY or commit Sparkle/public_ed_key"

KEY_DIR=$(mktemp -d)
trap 'rm -rf "$KEY_DIR"' EXIT
if [ -n "${SPARKLE_PRIVATE_KEY_FILE:-}" ]; then PRIVATE_KEY_FILE="$SPARKLE_PRIVATE_KEY_FILE"
elif [ -n "${SPARKLE_PRIVATE_KEY:-}" ]; then PRIVATE_KEY_FILE="$KEY_DIR/sparkle_private_key"; printf '%s' "$SPARKLE_PRIVATE_KEY" > "$PRIVATE_KEY_FILE"
else die "no Sparkle private key: set SPARKLE_PRIVATE_KEY_FILE or SPARKLE_PRIVATE_KEY"; fi
[ -s "$PRIVATE_KEY_FILE" ] || die "Sparkle private key file is empty: $PRIVATE_KEY_FILE"
[ -z "${SPARKLE_BIN:-}" ] || [ -x "$SPARKLE_BIN/sign_update" ] || die "no sign_update in SPARKLE_BIN ($SPARKLE_BIN)"

notary_args=()
if [ "$SKIP_NOTARIZE" -eq 0 ]; then
    if [ -n "${NOTARY_PROFILE:-}" ]; then notary_args=(--keychain-profile "$NOTARY_PROFILE")
    elif [ -n "${NOTARY_KEY_PATH:-}" ] && [ -n "${NOTARY_KEY_ID:-}" ] && [ -n "${NOTARY_ISSUER:-}" ]; then
        notary_args=(--key "$NOTARY_KEY_PATH" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER")
    else die "notarization needs NOTARY_PROFILE or NOTARY_KEY_PATH/NOTARY_KEY_ID/NOTARY_ISSUER (or --skip-notarize)"; fi
fi
INSTALLER_IDENTITY=""
[ "$UNSIGNED_PKG" -eq 0 ] && INSTALLER_IDENTITY=$(resolve_identity "Developer ID Installer" "${DEVELOPER_ID_INSTALLER:-}" basic DEVELOPER_ID_INSTALLER)

BUILD_NUMBER=$(git rev-list --count HEAD)
[ "$(git rev-parse --is-shallow-repository)" = false ] || die "shallow clone: fetch full history (fetch-depth: 0)"

step "building $VERSION ($BUILD_NUMBER) signed with $APP_IDENTITY"
rm -rf "$BUILD/obj"
make RELEASE=1 EVA_RELEASE_BUILD=1 SIGN_ID="$APP_IDENTITY" BUILD_NUMBER="$BUILD_NUMBER" SPARKLE_PUBLIC_KEY="$PUBLIC_KEY" CACHE="$CACHE" BUILD="$BUILD" SPM_SCRATCH="$SPM_SCRATCH"
APP_WORK="$RELEASE_DIR/.app-work"
rm -rf "$APP_WORK"; mkdir -p "$APP_WORK"
ditto "$BUILD/EasyVirtualAudio.app" "$APP_WORK/EasyVirtualAudio.app"
APP="$APP_WORK/EasyVirtualAudio.app"
[ "$(/usr/libexec/PlistBuddy -c "Print :SUPublicEDKey" "$APP/Contents/Info.plist" 2>/dev/null)" = "$PUBLIC_KEY" ] || die "built app lacks expected SUPublicEDKey"
DRIVER="$APP/Contents/Library/Drivers/EasyVirtualAudio.driver"
SPARKLE="$APP/Contents/Frameworks/Sparkle.framework"
SIGN_UPDATE="${SPARKLE_BIN:-$SPM_SCRATCH/artifacts/sparkle/Sparkle/bin}/sign_update"
[ -x "$SIGN_UPDATE" ] || SIGN_UPDATE=$(command -v sign_update) || die "Sparkle's sign_update not found"
echo "    sign_update: $SIGN_UPDATE"
if [ -n "${SPARKLE_SIGN_UPDATE_SHA256:-}" ]; then
    actual=$(shasum -a 256 "$SIGN_UPDATE" | cut -d" " -f1)
    [ "$actual" = "$SPARKLE_SIGN_UPDATE_SHA256" ] || die "sign_update SHA-256 $actual != $SPARKLE_SIGN_UPDATE_SHA256"
fi

notarize() {
    local file="$1" target="$1"
    if [ "${file##*.}" = app ]; then target="$KEY_DIR/$(basename "$file").zip"; ditto -c -k --keepParent "$file" "$target"; fi
    xcrun notarytool submit "$target" "${notary_args[@]}" --wait --timeout 30m
    xcrun stapler staple "$file" && xcrun stapler validate "$file"
}

step "verifying signatures"
[ -d "$SPARKLE" ] || die "Sparkle.framework is not embedded in $APP"
for bundle in "$DRIVER" "$SPARKLE/Versions/B/XPCServices/Installer.xpc" "$SPARKLE/Versions/B/XPCServices/Downloader.xpc" \
              "$SPARKLE/Versions/B/Autoupdate" "$SPARKLE/Versions/B/Updater.app" "$SPARKLE" "$APP"; do
    codesign --verify --deep --strict -R "$REQUIREMENT" "$bundle" || die "$bundle not signed by Developer ID team $TEAM_ID"
    flags=$(codesign -dvv "$bundle" 2>&1)
    grep -q "flags=.*runtime" <<<"$flags" || die "$bundle lacks hardened runtime"
    grep -q "^Timestamp=" <<<"$flags" || die "$bundle lacks secure timestamp"
done
codesign -d --entitlements - --xml "$APP" 2>/dev/null | grep -q "com.apple.security.device.audio-input" || die "app lost audio-input entitlement"

if [ "$SKIP_NOTARIZE" -eq 0 ]; then
    step "notarizing the app"; notarize "$APP"
    spctl -a -t exec -vv "$APP" || die "Gatekeeper rejects notarized app"
else
    step "skipping notarization; Gatekeeper's view:"
    spctl -a -t exec -vv "$APP" 2>&1 || true
fi

SWAP_BACKUP="$RELEASE_DIR/.replacing"
drop_swap_backup() {
    rm -f "$SWAP_BACKUP/names"
    if [ "${EVA_RELEASE_FAULT:-}" = cleanup ]; then
        rm -f "$SWAP_BACKUP/EasyVirtualAudio-$VERSION.pkg"
        die "fault injected while deleting $SWAP_BACKUP"
    fi
    rm -rf "$SWAP_BACKUP"
}
restore_release_pair() {
    [ -d "$SWAP_BACKUP" ] || return 0
    [ -f "$SWAP_BACKUP/names" ] || { rm -rf "$SWAP_BACKUP"; return 0; }
    step "restoring the previous package and appcast"
    local name
    while IFS= read -r name; do
        if [ -e "$SWAP_BACKUP/$name" ]; then ln -f "$SWAP_BACKUP/$name" "$RELEASE_DIR/.$name.restore" && mv -f "$RELEASE_DIR/.$name.restore" "$RELEASE_DIR/$name"
        else rm -f "$RELEASE_DIR/$name"; fi
        [ "${EVA_RELEASE_FAULT:-}" != "restored-$name" ] || die "fault injected after restoring $name"
    done < "$SWAP_BACKUP/names"
    drop_swap_backup
}

step "building the installer package"
mkdir -p "$RELEASE_DIR"; rm -rf "$SWAP_BACKUP.tmp"; restore_release_pair
PKG_WORK="$RELEASE_DIR/.pkg-work"
rm -rf "$PKG_WORK"
mkdir -p "$PKG_WORK/app-root" "$PKG_WORK/driver-root/Library/Application Support/EasyVirtualAudio/staged" "$PKG_WORK/scripts" "$PKG_WORK/components"
export COPYFILE_DISABLE=1
ditto --noextattr --noqtn "$APP" "$PKG_WORK/app-root/EasyVirtualAudio.app"
ditto --noextattr --noqtn "$DRIVER" "$PKG_WORK/driver-root/Library/Application Support/EasyVirtualAudio/staged/EasyVirtualAudio.driver"
cp -X pkg/scripts/postinstall scripts/driver-swap.sh "$PKG_WORK/scripts/"
chmod 755 "$PKG_WORK/scripts/"*

for part in app driver; do
    plist="$PKG_WORK/$part.plist"
    pkgbuild --analyze --root "$PKG_WORK/$part-root" "$plist" >/dev/null
    i=0
    while /usr/libexec/PlistBuddy -c "Print :$i" "$plist" >/dev/null 2>&1; do
        /usr/libexec/PlistBuddy -c "Set :$i:BundleIsRelocatable false" "$plist" 2>/dev/null || /usr/libexec/PlistBuddy -c "Add :$i:BundleIsRelocatable bool false" "$plist"
        /usr/libexec/PlistBuddy -c "Set :$i:BundleOverwriteAction upgrade" "$plist" 2>/dev/null || true
        i=$((i + 1))
    done
done

pkgbuild --root "$PKG_WORK/app-root" --component-plist "$PKG_WORK/app.plist" --identifier de.sakros.EasyVirtualAudio.app --version "$VERSION" --install-location /Applications "$PKG_WORK/components/app.pkg"
pkgbuild --root "$PKG_WORK/driver-root" --component-plist "$PKG_WORK/driver.plist" --identifier de.sakros.EasyVirtualAudio.driver --version "$VERSION" --scripts "$PKG_WORK/scripts" --install-location / "$PKG_WORK/components/driver.pkg"

sed -e "s/@VERSION@/$VERSION/g" pkg/Distribution.xml.in > "$PKG_WORK/Distribution.xml"
xmllint --noout "$PKG_WORK/Distribution.xml"
PKG="$PKG_WORK/EasyVirtualAudio-$VERSION.pkg" APPCAST="$PKG_WORK/appcast.xml" UNSIGNED="$PKG_WORK/EasyVirtualAudio-unsigned.pkg"
ditto pkg/resources "$PKG_WORK/resources"; cp LICENSE "$PKG_WORK/resources/LICENSE.txt"
productbuild --distribution "$PKG_WORK/Distribution.xml" --resources "$PKG_WORK/resources" --package-path "$PKG_WORK/components" "$UNSIGNED"

if [ -n "$INSTALLER_IDENTITY" ]; then
    step "signing the package with $INSTALLER_IDENTITY"
    productsign --sign "$INSTALLER_IDENTITY" --timestamp "$UNSIGNED" "$PKG"
    pkgutil --check-signature "$PKG" | grep -q "Developer ID Installer: .*($TEAM_ID)" || die "package signature check failed"
else
    step "leaving the package unsigned (--unsigned-pkg)"; cp "$UNSIGNED" "$PKG"
fi
if [ "$SKIP_NOTARIZE" -eq 0 ]; then
    [ -n "$INSTALLER_IDENTITY" ] || die "an unsigned package can't be notarized"
    step "notarizing the package"; notarize "$PKG"
    spctl -a -t install -vv "$PKG" || die "Gatekeeper rejects notarized package"
fi

step "writing appcast.xml"
NOTES_HTML=$(scripts/changelog-html.sh "$VERSION") || die "CHANGELOG.md has no section for $VERSION"
case "$NOTES_HTML" in *"]]>"*) die "CHANGELOG.md's $VERSION section contains ]]>" ;; esac
SIGNATURE=$("$SIGN_UPDATE" --ed-key-file "$PRIVATE_KEY_FILE" "$PKG" 2>&1) || die "sign_update could not sign the package: $SIGNATURE"
ED_SIG=$(sed -n 's/.*sparkle:edSignature="\([^"]*\)".*/\1/p' <<<"$SIGNATURE")
LENGTH=$(sed -n 's/.*length="\([0-9]*\)".*/\1/p' <<<"$SIGNATURE")
[ -n "$ED_SIG" ] && [ -n "$LENGTH" ] || die "sign_update printed no signature: $SIGNATURE"
URL="https://github.com/S4kr0s/EasyVirtualAudio/releases/download/v$VERSION/$(basename "$PKG")"
DATE=$(LC_ALL=C date -u "+%a, %d %b %Y %H:%M:%S +0000")
cat > "$APPCAST" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>EasyVirtualAudio</title>
    <link>https://github.com/S4kr0s/EasyVirtualAudio</link>
    <item>
      <title>EasyVirtualAudio $VERSION</title>
      <pubDate>$DATE</pubDate>
      <sparkle:version>$BUILD_NUMBER</sparkle:version>
      <sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>15.0</sparkle:minimumSystemVersion>
      <description><![CDATA[
$NOTES_HTML
      ]]></description>
      <sparkle:fullReleaseNotesLink>https://github.com/S4kr0s/EasyVirtualAudio/releases</sparkle:fullReleaseNotesLink>
      <enclosure url="$URL" length="$LENGTH" type="application/octet-stream"
                 sparkle:installationType="package" sparkle:edSignature="$ED_SIG"/>
    </item>
  </channel>
</rss>
XML

step "verifying the appcast against the app's public key"
swift scripts/verify-appcast.swift "$APPCAST" "$PKG" "$APP" "$VERSION" "$BUILD_NUMBER" || die "appcast does not verify"

for f in "$PKG" "$APPCAST"; do cp "$f" "$RELEASE_DIR/.$(basename "$f").partial"; done
mkdir "$SWAP_BACKUP.tmp"
for f in "$PKG" "$APPCAST"; do
    name=$(basename "$f")
    [ ! -e "$RELEASE_DIR/$name" ] || ln "$RELEASE_DIR/$name" "$SWAP_BACKUP.tmp/$name"
    echo "$name" >> "$SWAP_BACKUP.tmp/names"
done
mv "$SWAP_BACKUP.tmp" "$SWAP_BACKUP"
for f in "$PKG" "$APPCAST"; do
    mv -f "$RELEASE_DIR/.$(basename "$f").partial" "$RELEASE_DIR/$(basename "$f")"
    [ "${EVA_RELEASE_FAULT:-}" != "after-$(basename "$f")" ] || die "fault injected after replacing $(basename "$f")"
done
drop_swap_backup
rm -rf "$PKG_WORK" "$APP_WORK"
step "done: $RELEASE_DIR/$(basename "$PKG") and $RELEASE_DIR/appcast.xml"
