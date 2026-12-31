#!/bin/bash
# Builds dist/Pulse.app: the menu bar app with the pulse CLI and the pulsed
# daemon bundled in Contents/Helpers, and the service Pulse registers with
# SMAppService (Contents/Library/LaunchDaemons, run by Contents/MacOS/pulse-launcher).
#   scripts/build-app.sh [--compile | --assemble]
# With no option, both. The release preview runs them apart, to compile before the
# signing certificate is loaded: --compile needs no key; --assemble compiles nothing
# (for a release), runs no build product, and signs what --compile left in .build.
# The version comes from Sources/ProductIdentity/PulseVersion.swift (set it first
# with scripts/set-version.sh for a release); a plain build is 0.0.0-dev.
#
# Signing (scripts/signing/common.sh, CONTRIBUTING.md › Signing):
#   PULSE_SIGNING_KEYCHAIN set (import-identity.sh): the release certificate and the
#     committed launcher, which must pin it;
#   else the development identity (make-identity.sh --dev), with a launcher built
#     for it on this Mac;
#   else ad hoc, without the service: such a build can't install fan control.
# PULSE_RELEASE=1 (package.sh) accepts the release certificate only.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/scripts/signing/common.sh"
COMPILE=1
ASSEMBLE=1
case "${1:-}" in
"") ;;
--compile) ASSEMBLE="" ;;
--assemble) COMPILE="" ;;
*)
    echo "error: build-app.sh no longer takes a version; run scripts/set-version.sh $1 first" >&2
    exit 1
    ;;
esac
# What --compile hands to --assemble: the version, the service's plist and the binaries' checksums.
COMPILED="$ROOT/.build/pulse-compiled"

# Before compiling, so that a build that can't be signed fails at once.
if [[ -n "$ASSEMBLE" ]]; then
pulse_signing_setup
if [[ "${PULSE_RELEASE:-}" == 1 && "$SIGN_MODE" != release ]]; then
    echo "error: a release is signed with the \"$PULSE_RELEASE_CERT_NAME\" certificate: load it with" >&2
    echo "       scripts/signing/import-identity.sh and export what it prints (CONTRIBUTING.md › Signing)." >&2
    exit 1
fi
case "$SIGN_MODE" in
release)
    if ! reason="$(pulse_launcher_matches "$LAUNCHER_DIR" "$SIGN_SHA1")"; then
        echo "error: the committed launcher can't run pulsed signed by this certificate: $reason" >&2
        echo "       Build it once with scripts/signing/build-launcher.sh --release (CONTRIBUTING.md › Signing)." >&2
        exit 1
    fi
    ;;
dev)
    if ! pulse_launcher_matches "$LAUNCHER_DIR" "$SIGN_SHA1" >/dev/null; then
        echo "==> Building the development launcher (pinned to \"$PULSE_DEV_CERT_NAME\")"
        "$ROOT/scripts/signing/build-launcher.sh" --dev >/dev/null
    fi
    ;;
adhoc)
    echo "==> No signing identity: an ad hoc build, which can't install the fan control service."
    echo "    For one that can: scripts/signing/make-identity.sh --dev"
    ;;
esac
fi # -n $ASSEMBLE
VERSION="$("$ROOT/scripts/set-version.sh")"
# CFBundleShortVersionString must be numeric; the full version is shown by the app itself.
SHORT_VERSION="${VERSION%%-*}"
BUILD="$(git -C "$ROOT" rev-list --count HEAD 2>/dev/null || echo 1)"
APP="$ROOT/dist/Pulse.app"
CONTENTS="$APP/Contents"

if [[ -n "$COMPILE" ]]; then
# SwiftUI's macros (@State, …) ship only with Xcode, not the Command Line Tools.
# Use Xcode for this build if the active developer directory is the CLT.
DEV_DIR="$(xcode-select -p 2>/dev/null || true)"
if [[ "$DEV_DIR" != *.app/Contents/Developer ]]; then
    XCODE="$(mdfind "kMDItemCFBundleIdentifier == 'com.apple.dt.Xcode'" 2>/dev/null | head -n 1)"
    [[ -z "$XCODE" && -d /Applications/Xcode.app ]] && XCODE=/Applications/Xcode.app
    if [[ -z "$XCODE" ]]; then
        echo "error: Pulse needs Xcode 26 or later; the Command Line Tools alone can't build the app." >&2
        echo "       Install Xcode, then run: sudo xcode-select -s /Applications/Xcode.app/Contents/Developer" >&2
        exit 1
    fi
    export DEVELOPER_DIR="$XCODE/Contents/Developer"
    echo "==> Active developer directory is ${DEV_DIR:-unset}; using $XCODE for this build"
    echo "    (to make it the default: sudo xcode-select -s $DEVELOPER_DIR)"
fi

rm -rf "$COMPILED"
echo "==> Building pulse and pulsed"
swift build -c release --package-path "$ROOT"
echo "==> Building Pulse"
swift build -c release --package-path "$ROOT/App" --product Pulse
mkdir -p "$COMPILED"
BUILT="$("$ROOT/.build/release/pulse" --version)"
[[ "$BUILT" == "$VERSION" ]] || { echo "error: the built pulse reports $BUILT, expected $VERSION" >&2; exit 1; }
# Written by pulse here, so that --assemble runs nothing that was just compiled.
"$ROOT/.build/release/pulse" service plist --app-service > "$COMPILED/$PULSE_APP_SERVICE_PLIST"
(cd "$ROOT" && shasum -a 256 .build/release/pulse .build/release/pulsed App/.build/release/Pulse) > "$COMPILED/SHA256SUMS"
echo "$VERSION" > "$COMPILED/version"
fi # -n $COMPILE

if [[ -z "$ASSEMBLE" ]]; then
    echo "Compiled $VERSION; assemble and sign it with: scripts/build-app.sh --assemble"
    exit 0
fi
if [[ ! -f "$COMPILED/version" ]]; then
    echo "error: nothing compiled: run scripts/build-app.sh --compile first" >&2
    exit 1
fi
if [[ "$(cat "$COMPILED/version")" != "$VERSION" ]]; then
    echo "error: the build products are for $(cat "$COMPILED/version"), not $VERSION: compile again" >&2
    exit 1
fi
if ! (cd "$ROOT" && shasum -a 256 --check --status "$COMPILED/SHA256SUMS"); then
    echo "error: the build products are missing or changed since they were compiled: compile again" >&2
    exit 1
fi

echo "==> Assembling $APP"
rm -rf "$APP"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Helpers" "$CONTENTS/Resources"
cp "$ROOT/App/.build/release/Pulse" "$CONTENTS/MacOS/Pulse"
cp "$ROOT/.build/release/pulse" "$ROOT/.build/release/pulsed" "$CONTENTS/Helpers/"
if [[ "$SIGN_MODE" != adhoc ]]; then
    # The launcher, copied as is (-p keeps its date too): macOS pins its exact bytes.
    cp -p "$LAUNCHER_DIR/$PULSE_LAUNCHER_NAME" "$CONTENTS/MacOS/$PULSE_LAUNCHER_NAME"
    mkdir -p "$CONTENTS/Library/LaunchDaemons"
    cp "$COMPILED/$PULSE_APP_SERVICE_PLIST" "$CONTENTS/Library/LaunchDaemons/"
    plutil -lint "$CONTENTS/Library/LaunchDaemons/$PULSE_APP_SERVICE_PLIST" >/dev/null
fi
# SwiftPM resource bundles, if any target gains resources.
find "$ROOT/App/.build/release" -maxdepth 1 -name "*.bundle" -exec cp -R {} "$CONTENTS/Resources/" \;
sed -e "s/__VERSION__/$SHORT_VERSION/" -e "s/__BUILD__/$BUILD/" "$ROOT/App/Resources/Info.plist" > "$CONTENTS/Info.plist"
plutil -lint "$CONTENTS/Info.plist" >/dev/null

echo "==> Icon"
ICONSET="$(mktemp -d)/AppIcon.iconset"
mkdir -p "$ICONSET"
for size in 16 32 128 256 512; do
    sips -z $size $size "$ROOT/assets/img/logo.png" --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
    sips -z $((size * 2)) $((size * 2)) "$ROOT/assets/img/logo.png" --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$CONTENTS/Resources/AppIcon.icns"
rm -rf "$(dirname "$ICONSET")"

echo "==> Signing ($SIGN_MODE${SIGN_SHA1:+, $SIGN_SHA1})"
codesign --force "${SIGN_ARGS[@]}" --identifier "$PULSE_DAEMON_SIGNING_ID" --options runtime "$CONTENTS/Helpers/pulsed"
codesign --force "${SIGN_ARGS[@]}" --identifier "$PULSE_CLI_SIGNING_ID" --options runtime "$CONTENTS/Helpers/pulse"
# Not --deep: the launcher keeps its own signature, and its bytes.
codesign --force "${SIGN_ARGS[@]}" --options runtime "$APP"
codesign --verify --strict "$APP"
if [[ "$SIGN_MODE" != adhoc ]]; then
    [[ "$(sha256_of "$CONTENTS/MacOS/$PULSE_LAUNCHER_NAME")" == "$(cat "$LAUNCHER_DIR/$PULSE_LAUNCHER_NAME.sha256")" ]] \
        || { echo "error: signing changed the launcher's bytes" >&2; exit 1; }
    # The launcher's dry run: it checks the bundled pulsed exactly as it will as root.
    "$CONTENTS/MacOS/$PULSE_LAUNCHER_NAME" >/dev/null || { echo "error: the launcher refuses this build's pulsed" >&2; exit 1; }
    echo "    the launcher accepts this pulsed (sha256 $(cat "$LAUNCHER_DIR/$PULSE_LAUNCHER_NAME.sha256"))"
fi

echo "Built $APP ($VERSION, build $BUILD, $SIGN_MODE)"
