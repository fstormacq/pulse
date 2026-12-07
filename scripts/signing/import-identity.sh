#!/bin/bash
# Loads the release identity into a temporary keychain, for a release build.
#   SIGNING_P12_PASSWORD=… scripts/signing/import-identity.sh <pulse-code-signing.p12>
# Prints PULSE_SIGNING_KEYCHAIN=… and PULSE_SIGNING_KEYCHAIN_PASSWORD=… lines:
# append them to $GITHUB_ENV in CI, or `export` them in a shell, then run
# make package. Delete the keychain afterwards:
#   security delete-keychain "$PULSE_SIGNING_KEYCHAIN"
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
source "$HERE/common.sh"

P12="${1:?usage: SIGNING_P12_PASSWORD=… import-identity.sh <file.p12>}"
: "${SIGNING_P12_PASSWORD:?set SIGNING_P12_PASSWORD to the .p12 password}"

KEYCHAIN="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/pulse-signing-$$-$RANDOM.keychain-db"
KEYCHAIN_PASSWORD="$(openssl rand -hex 24)"
[[ -z "${GITHUB_ACTIONS:-}" ]] || echo "::add-mask::$KEYCHAIN_PASSWORD" >&2

security create-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN"
security set-keychain-settings "$KEYCHAIN"
security unlock-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN"
security import "$P12" -k "$KEYCHAIN" -P "$SIGNING_P12_PASSWORD" -T /usr/bin/codesign >/dev/null
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$KEYCHAIN_PASSWORD" "$KEYCHAIN" >/dev/null
# On the GitHub runner, codesign --keychain finds the certificate but not its key
# ("no identity found") unless the keychain is on the user's search list.
# delete-keychain takes it off again.
SEARCH_LIST=()
while IFS= read -r line; do
    line="${line#"${line%%[![:space:]]*}"}"
    SEARCH_LIST+=("${line//\"/}")
done < <(security list-keychains -d user)
security list-keychains -d user -s "$KEYCHAIN" "${SEARCH_LIST[@]}"

SHA1="$(pulse_identity_sha1 "$KEYCHAIN" "$PULSE_RELEASE_CERT_NAME")"
if [[ -z "$SHA1" ]]; then
    security delete-keychain "$KEYCHAIN"
    echo "error: $P12 holds no \"$PULSE_RELEASE_CERT_NAME\" identity" >&2
    exit 1
fi
echo "Imported \"$PULSE_RELEASE_CERT_NAME\" ($SHA1) into $KEYCHAIN" >&2
echo "PULSE_SIGNING_KEYCHAIN=$KEYCHAIN"
echo "PULSE_SIGNING_KEYCHAIN_PASSWORD=$KEYCHAIN_PASSWORD"
