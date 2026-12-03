#!/bin/bash
# CI check of the committed launcher (packaging/launcher): its bytes match its
# .sha256, and it pins the requirement recorded next to it. The release copies
# it as is, so any change to it must be deliberate (build-launcher.sh --release).
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
source "$HERE/common.sh"

DIR="$PULSE_COMMITTED_LAUNCHER_DIR"
LAUNCHER="$DIR/$PULSE_LAUNCHER_NAME"
if [[ ! -f "$LAUNCHER" ]]; then
    echo "No committed launcher yet: releases can't be built until the maintainer runs"
    echo "scripts/signing/build-launcher.sh --release (CONTRIBUTING.md, Signing)."
    exit 0
fi
actual="$(sha256_of "$LAUNCHER")"
expected="$(cat "$LAUNCHER.sha256")"
if [[ "$actual" != "$expected" ]]; then
    echo "error: $LAUNCHER changed: sha256 $actual, expected $expected." >&2
    echo "       The launcher is rebuilt only on purpose, with build-launcher.sh --release." >&2
    exit 1
fi
pinned="$("$LAUNCHER" --requirement)"
if [[ "$pinned" != "$(cat "$DIR/requirement.txt")" ]]; then
    echo "error: $LAUNCHER pins '$pinned', not what requirement.txt says." >&2
    exit 1
fi
[[ "$pinned" == "identifier \"$PULSE_DAEMON_SIGNING_ID\" and certificate leaf = H\""* ]] \
    || { echo "error: unexpected pinned requirement: $pinned" >&2; exit 1; }
echo "Committed launcher OK: sha256 $actual, pins $pinned"
