#!/bin/bash
# Builds pulse-launcher, pinned to one signing certificate.
#
#   build-launcher.sh --release <certificate.pem | SHA-1>
#       The release launcher, into packaging/launcher, to commit. Only on purpose:
#       a new launcher means every user approves the service again.
#   build-launcher.sh --dev
#       A launcher pinned to the development identity (make-identity.sh --dev),
#       into $PULSE_SIGNING_HOME/dev/launcher; never committed. build-app.sh runs it.
#   build-launcher.sh --check
#       Rebuilds the committed launcher and compares the bytes (same toolchain and
#       same sources as in packaging/launcher/BUILD-INFO).
#
# The binary must come out the same for the same sources and toolchain: fixed build
# directory and output name (the linker's signature embeds it), fixed target, an ad
# hoc signature (no timestamp), and a fixed modification time.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
source "$HERE/common.sh"

BUILD_DIR="/private/tmp/pulse-launcher-build"
TARGET="arm64-apple-macos13.0"

build() { # requirement → $BUILD_DIR/out/pulse-launcher
    local requirement="$1"
    rm -rf "$BUILD_DIR"
    mkdir -p "$BUILD_DIR/out"
    cp "$ROOT/Sources/ProductIdentity/ProductIdentity.swift" "$ROOT/Sources/PulseLauncherCore/Launcher.swift" \
       "$ROOT/Sources/pulse-launcher/main.swift" "$BUILD_DIR/"
    # Sources/pulse-launcher/LauncherPin.swift, with the requirement instead of the placeholder.
    printf 'enum LauncherPin {\n    static let requirement = #"%s"#\n}\n' "$requirement" > "$BUILD_DIR/LauncherPin.swift"
    (cd "$BUILD_DIR" && xcrun swiftc -O -wmo -target "$TARGET" -module-name PulseLauncher -o "out/$PULSE_LAUNCHER_NAME" \
        ProductIdentity.swift Launcher.swift LauncherPin.swift main.swift)
    codesign --force --sign - --identifier "$PULSE_LAUNCHER_SIGNING_ID" --options runtime "$BUILD_DIR/out/$PULSE_LAUNCHER_NAME"
    touch -t 202601010000 "$BUILD_DIR/out/$PULSE_LAUNCHER_NAME"
    local pinned
    pinned="$("$BUILD_DIR/out/$PULSE_LAUNCHER_NAME" --requirement)"
    [[ "$pinned" == "$requirement" ]] || { echo "error: the launcher pins '$pinned'" >&2; exit 1; }
}

install_into() { # directory
    local dir="$1" launcher="$1/$PULSE_LAUNCHER_NAME"
    mkdir -p "$dir"
    cp -p "$BUILD_DIR/out/$PULSE_LAUNCHER_NAME" "$launcher"
    sha256_of "$launcher" > "$launcher.sha256"
    "$launcher" --requirement > "$dir/requirement.txt"
    {
        echo "built: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
        echo "commit: $(git -C "$ROOT" rev-parse HEAD 2>/dev/null || echo unknown)"
        echo "target: $TARGET"
        echo "swiftc: $(xcrun swiftc --version 2>&1 | head -n 1)"
        echo "sha256: $(cat "$launcher.sha256")"
        echo "cdhash: $(codesign -dvvv "$launcher" 2>&1 | awk -F= '/^CDHash=/ {print $2}')"
    } > "$dir/BUILD-INFO"
    echo "Built $launcher"
    cat "$dir/BUILD-INFO"
}

case "${1:-}" in
--release)
    CERT="${2:?usage: build-launcher.sh --release <certificate.pem | SHA-1>}"
    if [[ -f "$CERT" ]]; then
        SHA1="$(openssl x509 -in "$CERT" -noout -fingerprint -sha1 | cut -d= -f2 | tr -d ':')"
    else
        SHA1="$CERT"
    fi
    [[ "$SHA1" =~ ^[0-9A-Fa-f]{40}$ ]] || { echo "error: not a SHA-1: $SHA1" >&2; exit 1; }
    build "$(pulse_requirement "$SHA1")"
    install_into "$PULSE_COMMITTED_LAUNCHER_DIR"
    echo
    echo "Commit packaging/launcher in a pull request. Every user approves the service once more after it ships."
    ;;
--dev)
    "$HERE/make-identity.sh" --dev >/dev/null
    security unlock-keychain -p "$PULSE_DEV_KEYCHAIN_PASSWORD" "$PULSE_DEV_KEYCHAIN"
    SHA1="$(pulse_identity_sha1 "$PULSE_DEV_KEYCHAIN" "$PULSE_DEV_CERT_NAME")"
    build "$(pulse_requirement "$SHA1")"
    install_into "$PULSE_DEV_LAUNCHER_DIR"
    ;;
--check)
    COMMITTED="$PULSE_COMMITTED_LAUNCHER_DIR/$PULSE_LAUNCHER_NAME"
    [[ -f "$COMMITTED" ]] || { echo "No committed launcher yet."; exit 0; }
    build "$(cat "$PULSE_COMMITTED_LAUNCHER_DIR/requirement.txt")"
    if cmp -s "$BUILD_DIR/out/$PULSE_LAUNCHER_NAME" "$COMMITTED"; then
        echo "The committed launcher is reproduced byte for byte."
    else
        echo "The rebuilt launcher differs from the committed one ($(sha256_of "$BUILD_DIR/out/$PULSE_LAUNCHER_NAME"))."
        echo "Check the toolchain and the commit in packaging/launcher/BUILD-INFO."
        exit 1
    fi
    ;;
*)
    sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'
    exit 1
    ;;
esac
