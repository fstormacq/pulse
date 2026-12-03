# Shared by the signing scripts and scripts/build-app.sh (sourced, not run).
#
# Pulse has no Apple Developer ID. Its service still runs from a binary that never
# changes (the launcher, see packaging/launcher), and the launcher only runs a
# `pulsed` signed by one self-signed certificate:
#   - releases: "Pulse Code Signing", whose key the maintainer keeps (a .p12, also
#     in the SIGNING_P12 secret) and whose hash the committed launcher pins;
#   - development builds: "Pulse Development Signing", made on each developer's Mac
#     by make-identity.sh --dev, with a launcher built locally that pins it and is
#     never committed;
#   - neither: an ad hoc build, which cannot install the service.
# CONTRIBUTING.md (Signing) describes the setup.

# These mirror Sources/ProductIdentity/ProductIdentity.swift (checked by SigningScriptsTests).
PULSE_DAEMON_SIGNING_ID="com.stormacq.pulse.pulsed"
PULSE_CLI_SIGNING_ID="com.stormacq.pulse.cli"
PULSE_LAUNCHER_SIGNING_ID="com.stormacq.pulse.launcher"
PULSE_LAUNCHER_NAME="pulse-launcher"
PULSE_APP_SERVICE_PLIST="com.stormacq.pulse.service.plist"

PULSE_RELEASE_CERT_NAME="Pulse Code Signing"
PULSE_DEV_CERT_NAME="Pulse Development Signing"
# Outside the repository, shared by every clone and worktree: the same development
# certificate and launcher for all of them, so one approval in System Settings lasts.
PULSE_SIGNING_HOME="${PULSE_SIGNING_HOME:-$HOME/.config/pulse-signing}"
PULSE_DEV_DIR="$PULSE_SIGNING_HOME/dev"
PULSE_DEV_KEYCHAIN="$PULSE_DEV_DIR/development.keychain-db"
# A local keychain holding a development key only: its password protects nothing.
PULSE_DEV_KEYCHAIN_PASSWORD="pulse-development"
PULSE_DEV_LAUNCHER_DIR="$PULSE_DEV_DIR/launcher"

pulse_repo_root() { cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd; }
PULSE_COMMITTED_LAUNCHER_DIR="$(pulse_repo_root)/packaging/launcher"

# The requirement the launcher pins, for a certificate's SHA-1.
pulse_requirement() {
    printf 'identifier "%s" and certificate leaf = H"%s"' "$PULSE_DAEMON_SIGNING_ID" "$(printf '%s' "$1" | tr 'A-F' 'a-f')"
}

# SHA-1 of the identity named $2 in keychain $1 (self-signed: not "valid", so no -v).
pulse_identity_sha1() {
    security find-identity -p codesigning "$1" 2>/dev/null | awk -v name="\"$2\"" 'index($0, name) {print $2; exit}'
}

sha256_of() { shasum -a 256 "$1" | cut -d' ' -f1; }

# Checks that launcher directory $1 holds a launcher pinned to certificate $2 whose
# bytes match its .sha256. Prints the reason and returns 1 otherwise.
pulse_launcher_matches() {
    local dir="$1" sha1="$2" launcher="$1/$PULSE_LAUNCHER_NAME"
    [[ -f "$launcher" ]] || { echo "no launcher in $dir"; return 1; }
    [[ "$(sha256_of "$launcher")" == "$(cat "$launcher.sha256" 2>/dev/null)" ]] \
        || { echo "$launcher does not match $launcher.sha256"; return 1; }
    local pinned expected
    pinned="$("$launcher" --requirement)"
    expected="$(pulse_requirement "$sha1")"
    [[ "$pinned" == "$expected" ]] || { echo "$launcher pins: $pinned
expected:            $expected"; return 1; }
}

# Picks how to sign, from the environment:
#   PULSE_SIGNING_KEYCHAIN (+ PULSE_SIGNING_KEYCHAIN_PASSWORD): release, from import-identity.sh;
#   otherwise the development keychain, if make-identity.sh --dev made one;
#   otherwise (or PULSE_SIGNING=adhoc) ad hoc.
# Sets SIGN_MODE (release, dev, adhoc), SIGN_ARGS (for codesign), SIGN_SHA1, LAUNCHER_DIR.
pulse_signing_setup() {
    SIGN_SHA1=""
    LAUNCHER_DIR=""
    if [[ -n "${PULSE_SIGNING_KEYCHAIN:-}" ]]; then
        SIGN_MODE=release
        [[ -z "${PULSE_SIGNING_KEYCHAIN_PASSWORD:-}" ]] \
            || security unlock-keychain -p "$PULSE_SIGNING_KEYCHAIN_PASSWORD" "$PULSE_SIGNING_KEYCHAIN"
        SIGN_SHA1="$(pulse_identity_sha1 "$PULSE_SIGNING_KEYCHAIN" "$PULSE_RELEASE_CERT_NAME")"
        [[ -n "$SIGN_SHA1" ]] || { echo "error: no \"$PULSE_RELEASE_CERT_NAME\" identity in $PULSE_SIGNING_KEYCHAIN" >&2; return 1; }
        SIGN_ARGS=(--keychain "$PULSE_SIGNING_KEYCHAIN" --sign "$SIGN_SHA1")
        LAUNCHER_DIR="$PULSE_COMMITTED_LAUNCHER_DIR"
    elif [[ "${PULSE_SIGNING:-}" != adhoc && -f "$PULSE_DEV_KEYCHAIN" ]]; then
        SIGN_MODE=dev
        security unlock-keychain -p "$PULSE_DEV_KEYCHAIN_PASSWORD" "$PULSE_DEV_KEYCHAIN"
        SIGN_SHA1="$(pulse_identity_sha1 "$PULSE_DEV_KEYCHAIN" "$PULSE_DEV_CERT_NAME")"
        [[ -n "$SIGN_SHA1" ]] || { echo "error: no \"$PULSE_DEV_CERT_NAME\" identity in $PULSE_DEV_KEYCHAIN" >&2; return 1; }
        SIGN_ARGS=(--keychain "$PULSE_DEV_KEYCHAIN" --sign "$SIGN_SHA1")
        LAUNCHER_DIR="$PULSE_DEV_LAUNCHER_DIR"
    else
        SIGN_MODE=adhoc
        SIGN_ARGS=(--sign -)
    fi
}
