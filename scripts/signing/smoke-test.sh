#!/bin/bash
# Runs the release signing path with a throwaway "Pulse Code Signing" identity:
# make-identity.sh --release, import-identity.sh, then codesign exactly as
# scripts/build-app.sh does. It needs no secret, so CI runs it on every pull
# request into dev: the release preview is the first place that signs for real,
# and a signing problem found there blocks a release.
#   scripts/signing/smoke-test.sh
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
source "$HERE/common.sh"

WORK="$(mktemp -d)"
KEYCHAIN=""
cleanup() {
    [[ -z "$KEYCHAIN" ]] || security delete-keychain "$KEYCHAIN" 2>/dev/null || true
    rm -rf "$WORK"
}
trap cleanup EXIT

"$HERE/make-identity.sh" --release "$WORK/identity" >/dev/null
env_lines="$(SIGNING_P12_PASSWORD="$(cat "$WORK/identity/pulse-code-signing.password")" \
    RUNNER_TEMP="$WORK" "$HERE/import-identity.sh" "$WORK/identity/pulse-code-signing.p12")"
while IFS='=' read -r key value; do
    export "$key=$value"
done <<< "$env_lines"
KEYCHAIN="$PULSE_SIGNING_KEYCHAIN"

pulse_signing_setup
[[ "$SIGN_MODE" == release ]] || { echo "error: signing mode $SIGN_MODE, expected release" >&2; exit 1; }

cp /usr/bin/true "$WORK/pulsed"
codesign --force "${SIGN_ARGS[@]}" --identifier "$PULSE_DAEMON_SIGNING_ID" --options runtime "$WORK/pulsed"
codesign --verify --strict "$WORK/pulsed"
codesign --verify -R="$(pulse_requirement "$SIGN_SHA1")" "$WORK/pulsed"
echo "Signing OK: a throwaway \"$PULSE_RELEASE_CERT_NAME\" ($SIGN_SHA1) signs as the release does"
