#!/bin/bash
# Install check (step I1): the service installed with macOS's approval
# (SMAppService) and the stable launcher, on a real Mac. Run in Terminal, as
# yourself (not with sudo). It builds two versions of Pulse, then walks you
# through each scenario: some steps are clicks in Pulse or System Settings, and
# the script waits for them and measures the result.
#
#   scripts/install-check.sh              every scenario, in order
#   scripts/install-check.sh 3 4          only these scenarios
#   scripts/install-check.sh --list       list the scenarios
#
# Scenarios:
#   1  migrate   from a classic install (Pulse 1.2.0: run it first, with its service installed)
#   2  fresh     uninstall from Settings, then install: explanation, notification, Login Items
#   3  update    an updated app (new version, same launcher) runs without a new approval
#   4  cli       the CLI sees the app's service and does not compete with it
#   5  tamper    the launcher refuses a pulsed that is not signed with the certificate
#   6  handback  scripts/handback-check.sh with the app's service
#   7  moved     Pulse.app moved after its service was approved: restart, then recovery
#
# The app under test replaces $TARGET (default /Applications/Pulse.app; set
# PULSE_TEST_APP to use another path). The builds are signed with the
# development identity (scripts/signing/make-identity.sh --dev, made if
# missing) unless PULSE_SIGNING_KEYCHAIN points to the release one. The
# version written for the builds is put back to the development value on exit.
# Results go to docs/campaign/install-<model>-<date>.md.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/scripts/signing/common.sh"
TARGET="${PULSE_TEST_APP:-/Applications/Pulse.app}"
VERSION_A="${VERSION_A:-1.3.0}"
VERSION_B="${VERSION_B:-1.3.1}"
WORK="${WORK:-$ROOT/dist/install-check}"
APP_SERVICE=com.stormacq.pulse.service
CLASSIC=com.stormacq.pulse.daemon
CLASSIC_PLIST=/Library/LaunchDaemons/$CLASSIC.plist
CLASSIC_HELPER=/Library/PrivilegedHelperTools/$CLASSIC
STAGED=/Library/PrivilegedHelperTools/$APP_SERVICE/pulsed
MODEL="$(sysctl -n hw.model)"
CHIP="$(sysctl -n machdep.cpu.brand_string)"
MACOS="$(sw_vers -productVersion)"
RESULTS_DIR="$ROOT/docs/campaign"
RESULTS="${RESULTS:-$RESULTS_DIR/install-$MODEL-$(date +%Y-%m-%d).md}"
PULSE="$TARGET/Contents/Helpers/pulse"

SCENARIOS=(migrate fresh update cli tamper handback moved)
TITLES=(
    "Move a classic 1.2.0 install into Pulse"
    "Uninstall, then a fresh install with approval"
    "Update without a new approval"
    "The CLI sees the app's service"
    "The launcher refuses a tampered pulsed"
    "Fans handed back (handback-check.sh)"
    "Pulse.app moved after the approval"
)

bold() { printf '\033[1m%s\033[0m\n' "$*"; }
info() { printf '  %s\n' "$*"; }
ask() { printf '\033[1m  → %s\033[0m\n' "$*"; }
now() { python3 -c 'import time; print("%.2f" % time.time())'; }
elapsed() { python3 -c "print('%.1f' % ($(now) - $1))"; }
pause() { read -r -p "    Press Return when done… " _; }

status() { "$PULSE" status --json 2>/dev/null | python3 -c "import json,sys; d=json.load(sys.stdin); print($1)" 2>/dev/null; }
daemon_version() { status 'd["daemon"].get("version")'; }
daemon_running() { [[ "$(status 'd["daemon"]["running"]')" == True ]]; }
daemon_stopped() { ! daemon_running; }
version_is() { [[ "$(daemon_version)" == "$1" ]]; }
installed_by() { "$PULSE" daemon status 2>/dev/null | sed -n 's/^  installed by: //p'; }
app_service_running() { daemon_running && [[ "$(installed_by)" == Pulse.app* ]]; }
# The service runs from the app under test, not from a copy moved or deleted since.
service_from_target() { app_service_running && [[ "$(installed_by)" == *"from $TARGET" ]]; }
app_service_loaded() { launchctl print "system/$APP_SERVICE" >/dev/null 2>&1; }
classic_loaded() { launchctl print "system/$CLASSIC" >/dev/null 2>&1; }
classic_gone() { ! classic_loaded && [[ ! -e $CLASSIC_PLIST && ! -e $CLASSIC_HELPER ]]; }
service_pid() { pgrep -f "^$STAGED" | head -1; }
fan_modes() { status '",".join(f["mode"] for f in d["fans"])'; }
fans_auto() { local m; m="$(fan_modes)"; [[ -n "$m" && "$m" != *manual* ]]; }
last_exit() { launchctl print "system/$APP_SERVICE" 2>/dev/null | sed -n 's/^	last exit code = //p'; }
app_running() { pgrep -x Pulse >/dev/null; }
quit_app() { osascript -e 'quit app "Pulse"' >/dev/null 2>&1; for _ in $(seq 50); do app_running || return 0; sleep 0.2; done; pkill -x Pulse; }

WAITED=""
poll() {
    local timeout=$1; shift
    local start; start="$(now)"
    while true; do
        if "$@"; then WAITED="$(elapsed "$start")"; return 0; fi
        if python3 -c "import sys; sys.exit(0 if $(now) - $start > $timeout else 1)"; then
            WAITED="$(elapsed "$start")"; return 1
        fi
        sleep 0.5
    done
}

init_results() {
    mkdir -p "$RESULTS_DIR"
    [[ -f "$RESULTS" ]] && return
    cat > "$RESULTS" <<EOF
# Install check: $MODEL

- **Mac**: $MODEL, $CHIP, macOS $MACOS
- **Builds**: $VERSION_A and $VERSION_B, signed $SIGN_MODE ($SIGN_SHA1), launcher sha256 $(cat "$LAUNCHER_DIR/$PULSE_LAUNCHER_NAME.sha256" 2>/dev/null)
- **App under test**: $TARGET
- **Start**: $(date '+%Y-%m-%d %H:%M:%S')

| # | Scenario | Result | Measurements |
|---|---|---|---|
EOF
}

record() {
    local mark
    case "$3" in ok) mark="OK";; fail) mark="FAIL";; *) mark="skipped";; esac
    printf '| %s | %s | %s | %s |\n' "$1" "$2" "$mark" "${4//|/\\|}" >> "$RESULTS"
    printf '  %-7s %s\n' "$mark" "$4"
}

# MARK: Builds

build() { # version → $WORK/<version>/Pulse.app
    local version=$1
    [[ -d "$WORK/$version/Pulse.app" ]] && return 0
    info "Building Pulse ${version}…"
    "$ROOT/scripts/set-version.sh" "$version" >/dev/null || return 1
    "$ROOT/scripts/build-app.sh" > "$WORK/build-$version.log" 2>&1 || { echo "build failed: $WORK/build-$version.log" >&2; return 1; }
    mkdir -p "$WORK/$version"
    ditto "$ROOT/dist/Pulse.app" "$WORK/$version/Pulse.app"
}

# Replaces the app under test like an update does: quit, swap the bundle, open.
install_app() { # version
    quit_app
    rm -rf "$TARGET"
    ditto "$WORK/$1/Pulse.app" "$TARGET"
    open "$TARGET"
    poll 20 app_running
}

launcher_sha() { shasum -a 256 "$1/Contents/MacOS/$PULSE_LAUNCHER_NAME" | cut -d' ' -f1; }

# MARK: Scenarios

t_migrate() {
    local id=1 title="${TITLES[0]}"
    if ! classic_loaded; then
        record "$id" "$title" skip "no classic service running: install Pulse 1.2.0 and its service first (brew install --cask fstormacq/tap/pulse@1.2.0, or its zip, then Install…)"
        return
    fi
    # The app that installed it: a 1.2.0 helper has no --version, it would start serving.
    local classic_version; classic_version="$(defaults read "$TARGET/Contents/Info" CFBundleShortVersionString 2>/dev/null || echo "?")"
    local config_before; config_before="$(shasum /etc/pulse/config.toml 2>/dev/null | cut -d' ' -f1)"
    install_app "$VERSION_A"
    ask "Pulse opens Settings › Service with the explanation in a sheet (or: popover › “Move fan control into Pulse”). Read it, click Continue."
    ask "Check the notification (“App Background Activity”), then turn Pulse on in System Settings › Login Items (Touch ID or password)."
    local start; start="$(now)"
    local moved=no
    poll 300 app_service_running && moved=yes
    local took="$WAITED"
    local gone=no
    poll 30 classic_gone && gone=yes
    # Kept when there was one; a 1.2.0 that never saved a curve has none.
    local config=no; [[ -f /etc/pulse/config.toml || -z "$config_before" ]] && config=yes
    local notes="classic $classic_version → app service $(daemon_version) in ${took} s (clicks included); classic job and files removed: $gone; /etc/pulse/config.toml kept: $config (sha1 before $config_before, after $(shasum /etc/pulse/config.toml 2>/dev/null | cut -d' ' -f1)); staged copy: $([[ -n "$(service_pid)" ]] && echo running || echo absent)"
    [[ $moved == yes && $gone == yes && $config == yes ]] && record "$id" "$title" ok "$notes" || record "$id" "$title" fail "$notes"
    info "Note the windows macOS showed: the notification text, the Login Items entry (name, icon), the Touch ID prompt."
}

t_fresh() {
    local id=2 title="${TITLES[1]}"
    app_running || install_app "$VERSION_A"
    if app_service_loaded; then
        ask "In Pulse › Settings › Service, click Uninstall… and confirm (no password expected)."
        local stopped=no
        poll 120 sh -c "! launchctl print system/$APP_SERVICE >/dev/null 2>&1" && stopped=yes
        local back=no
        poll 30 fans_auto && back=yes
        info "service unloaded: $stopped; fans with macOS: $back ($WAITED s)"
        [[ $stopped == yes ]] || { record "$id" "$title" fail "the service was not removed"; return; }
    fi
    ask "Click the Pulse icon › Install…: Settings opens at Service with the explanation in a sheet. Read it, then click Cancel. Nothing must happen."
    pause
    local cancelled=yes; app_service_loaded && cancelled=no
    ask "Now Install… again and Continue. Approve in System Settings › Login Items."
    local running=no
    poll 300 app_service_running && running=yes
    local notes="Cancel registered nothing: $cancelled; installed and running: $running (${WAITED} s, clicks included), version $(daemon_version), $(installed_by)"
    [[ $cancelled == yes && $running == yes ]] && record "$id" "$title" ok "$notes" || record "$id" "$title" fail "$notes"
}

t_update() {
    local id=3 title="${TITLES[2]}"
    app_service_running || { record "$id" "$title" skip "the app's service does not run (scenario 2 first)"; return; }
    local same_launcher=no
    [[ "$(launcher_sha "$WORK/$VERSION_A/Pulse.app")" == "$(launcher_sha "$WORK/$VERSION_B/Pulse.app")" ]] && same_launcher=yes
    if ! version_is "$VERSION_A"; then
        # Same version on both sides would not restart anything: start from $VERSION_A.
        info "Installing ${VERSION_A} first, so that ${VERSION_B} is a real update…"
        install_app "$VERSION_A"
        poll 60 version_is "$VERSION_A" || { record "$id" "$title" fail "the service did not move to $VERSION_A first ($(daemon_version))"; return; }
    fi
    local before; before="$(service_pid)"
    info "Installing ${VERSION_B} over ${VERSION_A}, like an update…"
    local start; start="$(now)"
    install_app "$VERSION_B"
    info "No click expected: Pulse restarts its service by itself."
    local updated=no
    poll 60 version_is "$VERSION_B" && updated=yes
    local took; took="$(elapsed "$start")"
    local after; after="$(service_pid)"
    local approval; approval="$(launchctl print "system/$APP_SERVICE" >/dev/null 2>&1 && echo kept || echo lost)"
    ask "Did macOS show any approval, notification or password prompt? (y/n)"
    local prompt; read -r -p "    " prompt
    local notes="launcher identical in both builds: $same_launcher; service $VERSION_B running: $updated, ${took} s after the swap (pid $before → $after); registration $approval; prompt seen: ${prompt:-?}; last exit $(last_exit)"
    [[ $same_launcher == yes && $updated == yes && -n "$after" && "$after" != "$before" && $prompt != y* ]] && record "$id" "$title" ok "$notes" || record "$id" "$title" fail "$notes"
}

t_cli() {
    local id=4 title="${TITLES[3]}"
    app_service_running || { record "$id" "$title" skip "the app's service does not run"; return; }
    local by; by="$(installed_by)"
    local doctor; doctor="$("$PULSE" doctor 2>/dev/null | grep -i 'service' | head -2 | tr '\n' ' ')"
    info "sudo pulse daemon install must refuse (password needed)…"
    local refusal; refusal="$(sudo "$PULSE" daemon install 2>&1 >/dev/null)"
    local refused=no; [[ "$refusal" == *"already runs the fan control service"* ]] && refused=yes
    local classic=no; classic_gone && classic=yes
    local notes="daemon status: installed by $by; doctor: ${doctor:-?}; daemon install refused: $refused; no classic install left: $classic"
    [[ "$by" == Pulse.app* && $refused == yes && $classic == yes ]] && record "$id" "$title" ok "$notes" || record "$id" "$title" fail "$notes"
}

t_tamper() {
    local id=5 title="${TITLES[4]}"
    app_service_running || { record "$id" "$title" skip "the app's service does not run"; return; }
    info "Re-signing the app's pulsed ad hoc, then restarting the service: the launcher must refuse it."
    codesign --force --sign - --options runtime "$TARGET/Contents/Helpers/pulsed" 2>/dev/null
    ask "In Pulse › Settings › Service, click Restart."
    local refused=no
    poll 60 daemon_stopped && refused=yes
    sleep 15
    local still=yes; daemon_running && still=no
    local back=no; fans_auto && back=yes
    local log; log="$(log show --last 2m --style compact --predicate 'subsystem == "com.stormacq.pulse" && category == "launcher"' 2>/dev/null | grep -m1 Refused)"
    info "Putting the signed app back…"
    install_app "$VERSION_B"
    info "No click expected: launchd starts the launcher again, which now accepts pulsed."
    local recovered=no
    poll 120 app_service_running && recovered=yes
    local notes="service stopped: $refused; not running 15 s later: $still; fans with macOS: $back; launcher log: ${log:-none}; recovered with the signed build: $recovered"
    [[ $refused == yes && $still == yes && $back == yes && $recovered == yes ]] && record "$id" "$title" ok "$notes" || record "$id" "$title" fail "$notes"
}

t_handback() {
    local id=6 title="${TITLES[5]}"
    app_service_running || { record "$id" "$title" skip "the app's service does not run"; return; }
    "$ROOT/scripts/handback-check.sh"
    local status=$?
    record "$id" "$title" "$([[ $status == 0 ]] && echo ok || echo fail)" "see the handback report in docs/campaign (exit $status)"
}

t_moved() {
    local id=7 title="${TITLES[6]}"
    app_service_running || { record "$id" "$title" skip "the app's service does not run"; return; }
    local moved="$HOME/Applications/Pulse.app" pulse_at_target="$PULSE"
    [[ ! -e "$moved" ]] || { record "$id" "$title" skip "$moved already exists"; return; }
    info "Quitting Pulse and moving it to $moved, like a person tidying their apps…"
    quit_app
    mkdir -p "$HOME/Applications"
    mv "$TARGET" "$moved" || { record "$id" "$title" fail "could not move $TARGET"; return; }
    PULSE="$moved/Contents/Helpers/pulse"
    open "$moved"; poll 20 app_running
    local survived=no; poll 10 app_service_running && survived=yes
    ask "In Pulse › Settings › Service, click Restart."
    pause
    local restarted=no; poll 30 app_service_running && restarted=yes
    local exit_moved; exit_moved="$(last_exit)"
    local recovered=n/a
    if [[ $restarted == no ]]; then
        ask "Settings › Service should say what is wrong and offer a fix. Note what it shows, then try it."
        pause
        recovered=no; poll 60 app_service_running && recovered=yes
    fi
    info "Putting Pulse back in ${TARGET}…"
    quit_app
    mv "$moved" "$TARGET" || { record "$id" "$title" fail "could not move $moved back to $TARGET"; return; }
    PULSE="$pulse_at_target"
    open "$TARGET"; poll 20 app_running
    # The service may still run from the moved copy: it is registered there.
    local back=no; poll 10 service_from_target && back=yes
    if [[ $back == no ]]; then
        info "The service still runs from: $(installed_by)"
        ask "Pulse is back in $TARGET: in Settings › Service, click Restart, then follow what it offers."
        pause
        poll 60 service_from_target && back="after clicks"
    fi
    local notes="service kept running after the move: $survived; Restart from the moved app: $restarted (launchd last exit: ${exit_moved:-none}); fixed from the moved app: $recovered; running again from $TARGET: $back"
    [[ $survived == yes && ( $restarted == yes || $recovered == yes ) && $back != no ]] && record "$id" "$title" ok "$notes" || record "$id" "$title" fail "$notes"
}

# MARK: Main

case "${1:-}" in
    --list) for i in "${!SCENARIOS[@]}"; do printf '%2d  %s\n' $((i + 1)) "${TITLES[$i]}"; done; exit 0;;
    -h|--help) sed -n '2,26p' "$0"; exit 0;;
esac
[[ $EUID -ne 0 ]] || { echo "Run this as yourself, not with sudo." >&2; exit 1; }
python3 -c 'import json' 2>/dev/null || { echo "python3 is required (xcode-select --install)." >&2; exit 1; }

[[ -n "${PULSE_SIGNING_KEYCHAIN:-}" ]] || "$ROOT/scripts/signing/make-identity.sh" --dev >/dev/null
pulse_signing_setup || exit 1
[[ "$SIGN_MODE" != adhoc ]] || { echo "No signing identity: scripts/signing/make-identity.sh --dev" >&2; exit 1; }

bold "Pulse install check on $MODEL ($CHIP, macOS $MACOS)"
info "App under test: $TARGET (replaced by the builds)"
read -r -p "  Continue? (y/n) " answer
[[ "$answer" == y* ]] || exit 0

# Only the app under test: another Pulse (a development build, an older
# version) would answer the clicks meant for it.
others="$(ps -axo pid=,command= | awk -v t="$TARGET/Contents/MacOS/Pulse" '$2 ~ /\/Contents\/MacOS\/Pulse$/ && $2 != t {print "    " $0}')"
if [[ -n "$others" ]]; then
    echo "Quit these other copies of Pulse first:" >&2
    echo "$others" >&2
    exit 1
fi

trap '"$ROOT/scripts/set-version.sh" --dev >/dev/null' EXIT
mkdir -p "$WORK"
build "$VERSION_A" && build "$VERSION_B" || exit 1
"$ROOT/scripts/set-version.sh" --dev >/dev/null
init_results
info "Results: $RESULTS"

SELECTED=("$@")
[[ ${#SELECTED[@]} -gt 0 ]] || SELECTED=($(seq 1 ${#SCENARIOS[@]}))
for n in "${SELECTED[@]}"; do
    i=$((n - 1))
    bold "$n. ${TITLES[$i]}"
    "t_${SCENARIOS[$i]}"
done
bold "Done: $RESULTS"
