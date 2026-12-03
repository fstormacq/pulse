#!/bin/bash
# Fan handback check (step H). Run in Terminal, as yourself (not with sudo),
# with the Pulse.app under test open, the service installed from that same
# build (Settings › Service › Install…, or for a classic install
# sudo <app>/Contents/Helpers/pulse daemon install), and
# "Keep curves running when Pulse is closed" off:
#
#   scripts/handback-check.sh             every scenario, in order
#   scripts/handback-check.sh 1 3         only these scenarios
#   scripts/handback-check.sh --list      list the scenarios
#
# It applies an aggressive test curve (fans well above idle), then for each
# scenario breaks the link between Pulse and the fans and measures how long
# the fans take to go back to macOS (every fan's mode "auto"), and whether the
# curve comes back when it should. The script asks for your password (sudo)
# for the scenarios that kill or reinstall the service. Results go to
# docs/campaign/handback-<model>-<date>.md. The profile is restored and the
# test curve deleted on exit, even after Ctrl-C.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$(ps -o comm= -p "$(pgrep -x Pulse | head -1)" 2>/dev/null | sed -n 's|\(.*\.app\)/Contents/MacOS/Pulse$|\1|p')"
[[ -n "$APP" ]] || APP="$ROOT/dist/Pulse.app"
# Always the app's own CLI: a `pulse` on the PATH (Homebrew) may be another
# version, which cannot read the lease and would reinstall its own service.
PULSE="$APP/Contents/Helpers/pulse"
MODEL="$(sysctl -n hw.model)"
CHIP="$(sysctl -n machdep.cpu.brand_string)"
MACOS="$(sw_vers -productVersion)"
RESULTS_DIR="$ROOT/docs/campaign"
RESULTS="${RESULTS:-$RESULTS_DIR/handback-$MODEL-$(date +%Y-%m-%d).md}"
CONFIG=/etc/pulse/config.toml
# Pulse.app's service (SMAppService) runs the launcher's checked copy; a classic
# install (pulse daemon install) its own copy.
APP_SERVICE_LABEL=com.stormacq.pulse.service
if launchctl print "system/$APP_SERVICE_LABEL" >/dev/null 2>&1; then
    APP_SERVICE=yes
    DAEMON_PATH=/Library/PrivilegedHelperTools/$APP_SERVICE_LABEL/pulsed
else
    APP_SERVICE=no
    DAEMON_PATH=/Library/PrivilegedHelperTools/com.stormacq.pulse.daemon
fi
CURVE=handback-check
# How long a scenario may take before it counts as failed.
HANDBACK_TIMEOUT="${HANDBACK_TIMEOUT:-30}"
RESUME_TIMEOUT="${RESUME_TIMEOUT:-30}"

bold() { printf '\033[1m%s\033[0m\n' "$*"; }
info() { printf '  %s\n' "$*"; }

# `status 'expr'` evaluates a Python expression on `pulse status --json` (d).
# Without the service, the CLI reads the SMC directly: fan modes stay readable.
status() { "$PULSE" status --json 2>/dev/null | python3 -c "import json,sys; d=json.load(sys.stdin); print($1)" 2>/dev/null; }
now() { python3 -c 'import time; print("%.2f" % time.time())'; }
elapsed() { python3 -c "print('%.1f' % ($(now) - $1))"; }
daemon_pid() { pgrep -f "^$DAEMON_PATH" | head -1; }
cli_version() { "$PULSE" --version 2>/dev/null; }
daemon_version() { status 'd["daemon"].get("version")'; }
same_version() { [[ "$(daemon_version)" == "$(cli_version)" ]]; }
app_running() { pgrep -x Pulse >/dev/null; }
app_stopped() { ! app_running; }
fan_modes() { status '",".join(f["mode"] for f in d["fans"])'; }
fan_rpms() { status '",".join(str(round(f.get("actualRPM") or 0)) for f in d["fans"])'; }
# Every fan back with macOS / every fan under Pulse.
fans_auto() { local m; m="$(fan_modes)"; [[ -n "$m" && "$m" != *manual* && "$m" != *unknown* ]]; }
fans_manual() { [[ "$(fan_modes)" == *manual* ]]; }
curve_running() { [[ "$(status 'd.get("profile")')" == "$CURVE" ]] && fans_manual; }
daemon_running() { [[ "$(status 'd["daemon"]["running"]')" == True ]]; }

# `poll <timeout> <command…>`: sets WAITED to the seconds until the command
# succeeded (polled every ~0.3 s); returns 1 on timeout.
WAITED=""
poll() {
    local timeout=$1; shift
    local start; start="$(now)"
    while true; do
        if "$@"; then WAITED="$(elapsed "$start")"; return 0; fi
        if python3 -c "import sys; sys.exit(0 if $(now) - $start > $timeout else 1)"; then
            WAITED="$(elapsed "$start")"; return 1
        fi
        sleep 0.3
    done
}

open_app() { open "$APP"; poll 20 app_running; }

# MARK: Results

init_results() {
    mkdir -p "$RESULTS_DIR"
    [[ -f "$RESULTS" ]] && return
    cat > "$RESULTS" <<EOF
# Fan handback check: $MODEL

- **Mac**: $MODEL, $CHIP, macOS $MACOS, fans: $(status 'len(d["fans"])')
- **Pulse**: $APP, CLI $(cli_version), service $(daemon_version)
- **Test curve**: $CURVE (points 20 °C: 60 %, 105 °C: max)
- **Start**: $(date '+%Y-%m-%d %H:%M:%S')

| # | Scenario | Result | Measurements |
|---|---|---|---|
EOF
}

# record <id> <name> <ok|fail|skip> <notes>
record() {
    local mark
    case "$3" in ok) mark="OK";; fail) mark="FAIL";; *) mark="skipped";; esac
    printf '| %s | %s | %s | %s |\n' "$1" "$2" "$mark" "${4//|/\\|}" >> "$RESULTS"
    printf '  %-7s %s\n' "$mark" "$4"
}

# MARK: Setup and restore

ORIGINAL_PROFILE=""

setup_curve() {
    "$PULSE" fan curve set "$CURVE" --label "Handback check" --points 20:60%,105:max >/dev/null || return 1
}

# The test curve drives the fans: true once they run under it.
start_curve() {
    app_running || open_app || return 1
    "$PULSE" fan profile "$CURVE" >/dev/null 2>&1
    poll 20 curve_running
}

restore() {
    app_running || open "$APP"
    if [[ -n "$ORIGINAL_PROFILE" && "$ORIGINAL_PROFILE" != None && "$ORIGINAL_PROFILE" != "$CURVE" ]]; then
        "$PULSE" fan profile "$ORIGINAL_PROFILE" >/dev/null 2>&1
    else
        "$PULSE" fan profile auto >/dev/null 2>&1
    fi
    "$PULSE" fan curve delete "$CURVE" >/dev/null 2>&1
    echo
    bold "Restored profile ${ORIGINAL_PROFILE:-auto}. Results: $RESULTS"
}

# MARK: Scenarios

SCENARIOS=(app_quit app_kill daemon_kill_app_open daemon_kill_app_closed uninstall)
TITLES=(
    "Quit Pulse"
    "kill -9 of Pulse"
    "kill -9 of the service, Pulse open"
    "kill -9 of the service, Pulse closed"
    "pulse daemon uninstall, then install"
)

# Quitting (or killing) the app: the fans go back to macOS, the profile is
# kept, and the curve resumes when Pulse opens again.
app_gone() {
    local id=$1 title=$2 how=$3
    start_curve || { record "$id" "$title" fail "the test curve never took the fans ($(fan_modes))"; return; }
    local rpm_before; rpm_before="$(fan_rpms)"
    local start; start="$(now)"
    if [[ $how == quit ]]; then
        osascript -e 'quit app "Pulse"' >/dev/null 2>&1
    else
        pkill -9 -x Pulse
    fi
    poll 20 app_stopped
    local back=no handback="-"
    poll "$HANDBACK_TIMEOUT" fans_auto && back=yes
    handback="$(elapsed "$start")"
    sleep 5
    local rpm_after; rpm_after="$(fan_rpms)"
    local paused; paused="$(status 'd.get("pausedProfile")')"
    open_app
    local resumed=no
    poll "$RESUME_TIMEOUT" curve_running && resumed=yes
    local notes="fans back to macOS: $back in ${handback} s (RPM $rpm_before → $rpm_after 5 s later); paused profile: $paused; curve back after reopening: $resumed in ${WAITED} s"
    if [[ $back == yes && $paused == "$CURVE" && $resumed == yes ]]; then
        record "$id" "$title" ok "$notes"
    else
        record "$id" "$title" fail "$notes"
    fi
}

t_app_quit() { app_gone 1 "${TITLES[0]}" quit; }
t_app_kill() { app_gone 2 "${TITLES[1]}" kill; }

# kill -9 of the service: the fans stay where they were until launchd starts
# a new one. With Pulse open, the app takes the lease again and the curve
# resumes; with Pulse closed, the new service hands the fans back.
daemon_killed() {
    local id=$1 title=$2 app_open=$3
    start_curve || { record "$id" "$title" fail "the test curve never took the fans ($(fan_modes))"; return; }
    if [[ $app_open == no ]]; then
        osascript -e 'quit app "Pulse"' >/dev/null 2>&1
        poll 20 app_stopped
        poll "$HANDBACK_TIMEOUT" fans_auto
        # Without the app the fans are already macOS's: drive them from the
        # CLI so a stuck fan would show.
        "$PULSE" fan profile "$CURVE" >/dev/null 2>&1
        poll 20 curve_running || { record "$id" "$title" fail "could not drive the fans without the app ($(fan_modes))"; open_app; return; }
    fi
    local before; before="$(daemon_pid)"
    info "sudo kill -9 $before (password needed)…"
    sudo kill -9 "$before" || { record "$id" "$title" skip "sudo refused"; app_running || open_app; return; }
    local start; start="$(now)"
    local relaunched=no
    poll 60 sh -c "p=\$(pgrep -f '^$DAEMON_PATH' | head -1); [ -n \"\$p\" ] && [ \"\$p\" != $before ]" && relaunched=yes
    local relaunch="$WAITED"
    if [[ $app_open == yes ]]; then
        # The new service starts paused, hands the fans back, then the app
        # takes the lease again.
        local resumed=no
        poll "$RESUME_TIMEOUT" curve_running && resumed=yes
        local notes="service relaunched by launchd: $relaunched in ${relaunch} s; curve back: $resumed $(elapsed "$start") s after the kill"
        [[ $relaunched == yes && $resumed == yes ]] && record "$id" "$title" ok "$notes" || record "$id" "$title" fail "$notes"
    else
        local back=no
        poll "$HANDBACK_TIMEOUT" fans_auto && back=yes
        local stuck; stuck="$(elapsed "$start")"
        sleep 5
        local still=yes; fans_auto || still=no
        local notes="service relaunched by launchd: $relaunched in ${relaunch} s; fans back to macOS: $back, ${stuck} s after the kill (time left driven by the dead service); still with macOS 5 s later: $still"
        [[ $relaunched == yes && $back == yes && $still == yes ]] && record "$id" "$title" ok "$notes" || record "$id" "$title" fail "$notes"
        open_app
    fi
}

t_daemon_kill_app_open() { daemon_killed 3 "${TITLES[2]}" yes; }
t_daemon_kill_app_closed() { daemon_killed 4 "${TITLES[3]}" no; }

# Pulse.app's service: uninstalled and installed again from Settings, by hand
# (SMAppService has no command line). Timed from when the service is gone.
uninstall_app_service() {
    local id=$1 title=$2
    bold "  In Pulse › Settings › Service, click Uninstall… and confirm."
    local stopped=no
    poll 120 sh -c "[ -z \"\$(pgrep -f '^$DAEMON_PATH' | head -1)\" ]" && stopped=yes
    local start; start="$(now)"
    local back=no
    poll "$HANDBACK_TIMEOUT" fans_auto && back=yes
    local handback; handback="$(elapsed "$start")"
    sleep 5
    local still=yes; fans_auto || still=no
    bold "  Now click Install… then Continue, and turn Pulse on in System Settings › Login Items."
    local reinstalled=no
    poll 180 daemon_running && reinstalled=yes
    sleep 2
    local version_after; version_after="$(daemon_version)"
    local notes="service stopped: $stopped; fans back to macOS: $back, ${handback} s after it stopped; still with macOS 5 s later: $still; installed again: $reinstalled, version $version_after (CLI $(cli_version))"
    if [[ $stopped == yes && $back == yes && $still == yes && $reinstalled == yes && $version_after == "$(cli_version)" ]]; then
        record "$id" "$title" ok "$notes"
    else
        record "$id" "$title" fail "$notes"
    fi
    setup_curve
}

# Uninstalling the service hands the fans back at once and saves Auto; a
# new install starts on Auto.
t_uninstall() {
    local id=5 title="${TITLES[4]}"
    start_curve || { record "$id" "$title" fail "the test curve never took the fans ($(fan_modes))"; return; }
    if [[ $APP_SERVICE == yes ]]; then
        uninstall_app_service "$id" "Uninstall from Settings, then install again"
        return
    fi
    info "sudo pulse daemon uninstall (password needed)…"
    local start; start="$(now)"
    sudo "$PULSE" daemon uninstall >/dev/null || { record "$id" "$title" skip "sudo refused"; return; }
    local back=no
    poll "$HANDBACK_TIMEOUT" fans_auto && back=yes
    local handback; handback="$(elapsed "$start")"
    local stopped=yes; [[ -n "$(daemon_pid)" ]] && stopped=no
    sleep 5
    local still=yes; fans_auto || still=no
    info "sudo pulse daemon install…"
    local install_error
    install_error="$(sudo "$PULSE" daemon install 2>&1 >/dev/null)"
    local reinstalled=no
    poll 20 daemon_running && reinstalled=yes
    if [[ $reinstalled == no ]]; then
        # Never leave the Mac without its service: one more try.
        sudo "$PULSE" daemon install >/dev/null 2>&1 && poll 20 daemon_running && reinstalled=yes
    fi
    sleep 2
    local version_after; version_after="$(daemon_version)"
    local profile_after; profile_after="$(status 'd.get("profile")')"
    local notes="fans back to macOS: $back in ${handback} s (command included); service stopped: $stopped; still with macOS 5 s later: $still; reinstalled: $reinstalled, version $version_after (CLI $(cli_version)), profile $profile_after"
    if [[ $back == yes && $stopped == yes && $still == yes && $reinstalled == yes && $version_after == "$(cli_version)" && $profile_after == auto ]]; then
        record "$id" "$title" ok "$notes"
    else
        record "$id" "$title" fail "$notes; install error: ${install_error:-none}"
    fi
    # The uninstall deleted nothing but saved Auto; the curve is still there.
    setup_curve
}

# MARK: Main

case "${1:-}" in
    --list)
        for i in "${!SCENARIOS[@]}"; do printf '%2d  %s\n' $((i + 1)) "${TITLES[$i]}"; done; exit 0;;
    -h|--help)
        sed -n '2,16p' "$0"; exit 0;;
esac

[[ $EUID -ne 0 ]] || { echo "Run this as yourself, not with sudo: it opens Pulse and asks for your password when needed." >&2; exit 1; }
python3 -c 'import json' 2>/dev/null || { echo "python3 is required (xcode-select --install)." >&2; exit 1; }
[[ -x "$PULSE" ]] || { echo "No pulse CLI in $APP: open the Pulse.app under test (make app, then open dist/Pulse.app)." >&2; exit 1; }
[[ -n "$(daemon_pid)" ]] || { echo "The Pulse service is not running: install it first (Settings › Service)." >&2; exit 1; }
app_running || { echo "Open Pulse.app first." >&2; exit 1; }
if ! same_version; then
    echo "The running service is $(daemon_version) but the app under test is $(cli_version) ($APP)." >&2
    echo "If that is not the build you want to test, quit it and open the right one (make app, then open dist/Pulse.app)." >&2
    if [[ $APP_SERVICE == yes ]]; then
        echo "Then click Settings › Service › Restart (it runs the app's own pulsed) and run the script again." >&2
    else
        echo "Then install the service from that build and run the script again:" >&2
        echo "  sudo \"$PULSE\" daemon install" >&2
    fi
    exit 1
fi
[[ "$(status 'len(d["fans"])')" =~ ^[1-9] ]] || { echo "This Mac reports no fan: nothing to hand back." >&2; exit 1; }
if [[ "$(defaults read com.stormacq.pulse keepCurvesRunning 2>/dev/null)" == 1 ]]; then
    echo "Turn off Settings › Service › Keep curves running when Pulse is closed first." >&2; exit 1
fi
if ! grep -q '^follow_app = true' "$CONFIG" 2>/dev/null; then
    echo "The service does not follow the app yet ($CONFIG has no follow_app = true)." >&2
    echo "Keep Pulse open a few seconds so it takes the lease, and try again." >&2
    exit 1
fi

SELECTED=("$@")
[[ ${#SELECTED[@]} -gt 0 ]] || SELECTED=($(seq 1 ${#SCENARIOS[@]}))

bold "Pulse fan handback check on $MODEL ($CHIP, macOS $MACOS)"
info "Results: $RESULTS"
ORIGINAL_PROFILE="$(status 'd.get("pausedProfile") or d.get("profile")')"
setup_curve || { echo "Could not create the test curve." >&2; exit 1; }
init_results
trap restore EXIT
trap 'exit 130' INT

for n in "${SELECTED[@]}"; do
    index=$((n - 1))
    [[ $index -ge 0 && $index -lt ${#SCENARIOS[@]} ]] || { echo "No scenario $n (see --list)." >&2; continue; }
    echo
    bold "$n. ${TITLES[$index]}"
    "t_${SCENARIOS[$index]}"
done
