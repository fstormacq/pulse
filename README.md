<p align="center">
  <img src="assets/img/banner.png" alt="Pulse" width="600">
</p>

<p align="center">
  <a href="https://github.com/fstormacq/pulse/actions/workflows/release.yml"><img src="https://github.com/fstormacq/pulse/actions/workflows/release.yml/badge.svg?branch=main" alt="Release"></a>
  <img src="https://img.shields.io/badge/macOS-26%2B-000000?logo=apple&logoColor=white" alt="macOS 26 or later">
  <img src="https://img.shields.io/badge/Apple%20silicon-M1%2B-000000?logo=apple&logoColor=white" alt="Apple silicon">
  <a href="https://github.com/fstormacq/pulse/releases/latest"><img src="https://img.shields.io/github/v/release/fstormacq/pulse?label=release" alt="Latest release"></a>
</p>

# Pulse

**Your Mac's temperatures in the menu bar, and the fans under your control.**

Pulse is a small native app for Apple silicon Macs. It shows how hot your Mac runs and how fast its fans spin, and lets you decide how the fans react: quieter, cooler, or exactly to your own curve. A `pulse` command does the same from Terminal or over SSH.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/img/popover-dark.png">
    <img src="assets/img/popover-light.png" alt="The Pulse popover: CPU, GPU and board temperatures, fan speed, a two-minute history and the profile picker" width="320">
  </picture>
</p>

- **See** CPU, GPU and fan speed at a glance in the menu bar, with a dot that beats faster as your Mac heats up.
- **Choose** how the fans behave with one click: *Silent*, *Balanced*, *Performance*, or *Auto* to leave it to macOS.
- **Shape** your own fan curve on a chart, then check it with a built-in stress test.
- **Automate** it: *Performance* while a game is open, *Silent* on battery.
- **Stay safe**: Pulse always hands the fans back to macOS if anything goes wrong, and you can't turn that off.

Free and open source (MIT). Tested on a Mac mini M4 and a MacBook Pro M1 Pro.

## Install

You need an **Apple silicon Mac** (M1 or later) with **macOS 26** or later for the app.

```console
$ brew tap fstormacq/tap && brew trust fstormacq/tap
$ brew install --cask fstormacq/tap/pulse
```

Use the full name `fstormacq/tap/pulse`: Homebrew already has an unrelated app called `pulse`, which a plain `brew install --cask pulse` would install instead.

No Homebrew? Download `Pulse-<version>.zip` from the [latest release](https://github.com/fstormacq/pulse/releases/latest) and drag Pulse to Applications. Pulse isn't notarized by Apple, so the first time macOS refuses to open it: go to **System Settings › Privacy & Security** and click **Open Anyway**. With Homebrew, there is nothing to do.

### First launch

1. **Open Pulse** from Applications. It lives in the menu bar, not in the Dock.
2. **Click the Pulse icon**, then **Install…**. Pulse explains what it installs, then macOS asks you to turn Pulse on in **System Settings › Login Items**, with Touch ID or your password. This installs the small service that drives the fans. Until then, Pulse only shows temperatures.
3. **Pick a profile.** *Balanced* is a good start.

To have Pulse start with your Mac, turn on **Open Pulse at login** in Settings › General.

### What macOS will show you

Pulse needs administrator approval once, because only root can set fan speeds. Here is every window you will see, so none of them comes as a surprise:

1. **Pulse Settings opens at Service** and explains, in a sheet, what is installed and what comes next. Nothing happens until you click **Continue**.
2. **A notification, "App Background Activity"**: *"Pulse" can run in the background for all users*. Click it, or let Pulse open System Settings for you.
3. **System Settings › General › Login Items**: turn **Pulse** on, then confirm with Touch ID or your password. The window says *Login Items is trying to modify your system settings*: that's macOS asking you, not Pulse.

That's all. Updates replace the service without asking again. The service is a small program inside Pulse.app; it reads the sensors, sets the fan speeds and nothing else, and it stops when you move Pulse to the Trash. Its code is in this repository.

Downloaded the zip rather than using Homebrew? The very first launch shows macOS's usual warning for apps that Apple hasn't notarized (see above): Pulse is signed by its developer, not through Apple's paid program.

### Command line only

For a Mac you reach over SSH, or if you prefer Terminal (macOS 14 or later):

```console
$ brew tap fstormacq/tap && brew trust fstormacq/tap
$ brew install fstormacq/tap/pulse-cli
$ sudo pulse service install
```

The app already includes the `pulse` command, so install one or the other.

## Using Pulse

### The menu bar

The dot is coloured by temperature (green → yellow → orange → red) and beats like a heart when the Mac is warm, faster as it heats up. Next to it, the readings you choose: CPU and GPU temperature, fan speed, power draw, memory and swap in use.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/img/menubar-stacked-dark.png">
    <img src="assets/img/menubar-stacked-light.png" alt="Pulse dot with CPU 55° over FAN 1284" height="44">
  </picture>
  &nbsp;
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/img/menubar-heartbeat-dark.png">
    <img src="assets/img/menubar-heartbeat-light.png" alt="Heartbeat icon with CPU and fan readings" height="44">
  </picture>
  &nbsp;
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/img/menubar-pulse-dark.png">
    <img src="assets/img/menubar-pulse-light.png" alt="Pulse dot alone" height="44">
  </picture>
</p>

Click it for the details: average and hottest sensor per group, fan speed and what the curve asks for, memory in use (the bar turns yellow, then red, as macOS runs short of memory), the last few minutes of CPU and GPU temperature and fan speed, and the profiles. **Settings › General** changes the icon (pulse dot, heartbeat, fan, or none, in colour or monochrome) and the readings: drag them into the order you like, and click one to choose how it shows (average or hottest sensor, RPM or percent, memory as a percentage, GB used or GB free).

**How memory is counted.** Memory used is app memory + wired + compressed, from the kernel's page counts, the way `vm_stat`, `top` and most monitors read them. Two things are left out on purpose:

- **Purgeable caches.** Apps mark these as disposable, and macOS drops them the moment memory runs short, so they are not memory an app holds on to.
- **Memory outside the kernel's page lists.** About 0.5 GB on a 16 GB Mac is set aside at boot for firmware and hardware. No page count describes it, and it barely moves while the Mac runs.

Activity Monitor counts both, so it shows about 0.5–1 GB more than Pulse. Memory *pressure* is the same in both, since it comes straight from macOS.

### Profiles

| Profile | What it does |
|---|---|
| **Auto** | macOS drives the fans, as if Pulse weren't there. |
| **Silent** | Stays quiet until the chip gets really hot (from 80 °C), then catches up quickly. |
| **Balanced** | Calm at light load, then a decisive climb around 80 °C, whether the CPU or the GPU heats up. |
| **Performance** | Fans always spinning, rising steadily from 55 °C: cooler under sustained load. |

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/img/curves-dark.png">
    <img src="assets/img/curves-light.png" alt="Built-in fan curves: Silent, Balanced, Performance" width="720">
  </picture>
</p>

Apple silicon chips run hot by design: hot spots idle around 55–65 °C and reach 95–105 °C under load. That is normal.

### Your own curves

In **Settings › Curves**, change a preset directly (**Reset to Default** brings back the original), or click **+** to build a new curve step by step. Shape it on the chart: drag the ends of the ramp or free points, pick a shape, choose which sensors it watches and how fast the fans may speed up or slow down. A live marker shows the current temperature and the speed the curve would ask for.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/img/editor-dark.png">
    <img src="assets/img/editor-light.png" alt="Settings › Curves: the presets and your curves on the left; on the right, the editor of a curve made of points, with a live marker at 55 °C, its sensors and response settings" width="720">
  </picture>
</p>

Curves are in percent of each fan's own range, so one curve behaves the same on a Mac mini and on a MacBook Pro with two fans.

### Check a curve with a stress test

**Stress Test…** next to a curve heats every CPU core and the GPU for 1 to 5 minutes, records how the fans respond and how the Mac cools down, and puts the result next to the previous run. Tweak the curve, run it again, compare.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/img/stress-test-dark.png">
    <img src="assets/img/stress-test-light.png" alt="Stress test: temperatures, curve input and fan speed during two minutes of load and the cool-down, compared with the previous run" width="640">
  </picture>
</p>

### Automation

In **Settings › Automation**, rules switch the profile for you: while an app or game is open, in Low Power Mode, on battery, or on the power adapter. The first matching rule wins, and a profile you pick by hand wins until the rule's condition goes away.

### From Terminal or over SSH

```console
$ pulse                       # live view, same as pulse status --watch
Pulse  ● service 2.0.0  ·  profile balanced  ·  every 2 s

Temperatures
  CPU      ███████████░░░░░░░░░░░░░  56 °C  max 75 °C  Tp3P  12 sensors
  GPU      █████░░░░░░░░░░░░░░░░░░░  40 °C  max 42 °C  Tg0D  4 sensors
  Board    ████░░░░░░░░░░░░░░░░░░░░  37 °C  max 44 °C  Ts0M  13 sensors

Fans
  Fan 0    ██░░░░░░░░░░░░░░░░░░░░░░     9%  1341 RPM   → 1340 RPM · manual
           curve: 75 °C in, 73 °C smoothed → curve asks 1340 RPM

System
  Memory   █████████████████░░░░░░░    72%  11.6 / 16.0 GB · pressure normal
           app 4.3 · wired 2.0 · compressed 5.3 · swap 0.3 / 1.0 GB
  Power    18.2 W · thermal pressure nominal

  Safety   ● ok · ceiling 100 °C, hot spots 110 °C

$ pulse profile silent        # switch profile
$ pulse curve set night --from balanced --start 75 --max 60% --activate
$ pulse stress balanced night  # heat the Mac under each, compare
```

In a terminal, `pulse status` uses colours: green, amber and red as readings near their limit (`NO_COLOR=1` turns them off). Commands that show something accept `--json`. The [full list](#command-reference) is below.

## Updates

Pulse tells you when a new version is out, in the popover and in `pulse`. To update:

```console
$ brew upgrade --cask fstormacq/tap/pulse        # or: brew upgrade fstormacq/tap/pulse-cli
```

The fan service updates itself: the next time Pulse starts, it restarts its service with the new version, without asking anything. Your profiles and curves are kept. Coming from Pulse 1.2 or earlier, Pulse asks once to move its service into **System Settings › Login Items**. With the command line only, the next `pulse` command updates the service through `sudo`.

## How Pulse keeps your Mac safe

- **A temperature guard you can't turn off.** If a sensor stays above 100 °C (110 °C for the chip's hot spots), or if no sensor can be read, Pulse hands the fans back to macOS and notifies you. Near the limit it reads the sensors every second.
- **Quitting gives the fans back.** When Pulse quits, crashes or is force quit, macOS takes the fans back, and your curve resumes when you open Pulse again. To keep a curve running without the app, turn on **Settings › Service › Keep curves running when Pulse is closed**, or run `pulse config follow-app off`. Curves set only with the `pulse` command keep running, as they always have. A stress test cut short by a crash puts your profile back too.
- **The service never leaves a fan behind.** When it stops or is uninstalled, it hands every fan back to macOS first. If it is killed, launchd restarts it, and it takes over again: your curve if one should run, macOS otherwise.
- **One small privileged service.** Only `pulsed` writes to the hardware. The app and the `pulse` command ask it over XPC, and it checks every request.
- **It degrades gracefully.** If a macOS update changes the hardware interface, fan control turns read-only and says so.
- **It warns about other fan apps** (TG Pro, Macs Fan Control, Stats, …), which would fight over the fans.

## Uninstall

**Settings › Service › Uninstall Pulse Completely…** removes everything at once, without a password: macOS takes the fans back, then Pulse deletes its service, your curves and settings (`/etc/pulse`), the `pulse` command, its preferences, and moves itself to the Trash. Installed with Homebrew? Run `brew uninstall --cask fstormacq/tap/pulse` afterwards so Homebrew forgets it.

To keep your curves for later, use **Settings › Service › Uninstall…** instead: it only removes the service. Moving Pulse to the Trash also stops its service, and `brew uninstall --zap --cask fstormacq/tap/pulse` removes the rest.

Command line only:

```console
$ sudo pulse service uninstall      # stops the service and hands the fans back to macOS
$ brew uninstall fstormacq/tap/pulse-cli
```

## Help

- **[docs/HELP.md](docs/HELP.md)** explains every setting and what to do when something looks wrong. **Help** in the popover opens it.
- **Something wrong?** Run `pulse doctor` and paste the output in an [issue](https://github.com/fstormacq/pulse/issues). `pulse doctor --test-fans` also checks that each fan obeys.
- **MacBooks with an M3 or M4** use a fan unlock path not yet tested on real hardware. A `pulse doctor --test-fans` report from one is very welcome.

## Going further

<details>
<summary><b>How a curve turns temperature into fan speed</b></summary>

At every sensor read (every 2 s by default, 1 to 5 s in Settings › General › Sensors, optionally slower on battery):

1. Turn the curve's sensors into one temperature. Depending on the curve, it is the average of the **hottest group** (CPU or GPU), the **hottest sensor**, or the **average** of the groups. Sensors of powered-down parts are ignored, because an idle GPU reads ~0 °C.
2. **Smooth** it, so a one-second spike does not rev the fan.
3. Apply **hysteresis**: the temperature has to drop a few degrees before the fan slows down.
4. Read the speed off the curve, in percent: 0 % is the fan's minimum RPM, 100 % its maximum.
5. Limit how fast the speed changes. Rising is faster than falling: the fan ramps up quickly and winds down gently.

| Preset | Shape | Ramp | Speed | Smoothing | Hysteresis | Rise / fall |
|---|---|---|---|---|---|---|
| **Silent** | exponential (steepness 3), on the hottest sensor | 80 → 105 °C | 0 → 100 % | 10 s | 3 °C | 5 / 2 %/s |
| **Balanced** | sigmoid (steepness 10), on the hottest group | 60 → 100 °C | 0 → 100 % | 5 s | 2 °C | 4 / 1 %/s |
| **Performance** | linear, on the hottest group | 55 → 90 °C | 10 → 100 % | 5 s | 2 °C | 10 / 4 %/s |

</details>

<details>
<summary><b>What happens at 0 %</b></summary>

Below the ramp, a curve with a 0 % floor can do one of three things, chosen per curve (*At 0 %* in the editor, `--at-zero` in the CLI):

| | |
|---|---|
| **macOS decides** (default) | After 15 s at 0 %, Pulse hands the fan back to macOS. A cool MacBook stops its fans, as it does without Pulse; a Mac mini idles at its minimum. |
| **Minimum speed** | The fan holds its minimum: predictable, never stopped. |
| **Stopped** (experimental) | After 15 s at 0 %, Pulse stops the fan, even on a Mac mini, and restarts it as soon as a CPU or GPU sensor passes 75 °C or any other sensor 50 °C. |

> [!WARNING]
> **Stopping a fan may harm your Mac.** macOS never stops a Mac mini's fan, and parts without a temperature sensor may heat up without airflow. *Stopped* stays off unless you also opt in as root, in `/etc/pulse/config.toml`:
>
> ```toml
> [safety]
> allow_below_minimum = true
> ```
>
> then `pulse service restart`. The temperature guard stays active in every mode.

</details>

<details>
<summary><b>The configuration file</b></summary>

Everything lives in `/etc/pulse/config.toml`: readable, versionable, editable by hand or over SSH. The app and the CLI write the same file through the service.

```toml
[fan]
profile = "night"
interval = 2            # seconds between sensor reads, 1 to 5
battery_interval = 4    # optional: slower pace on battery

[[fan.curves]]
name = "night"
label = "Night"
sensors = ["Tp*"]       # CPU hot spots; "Tg*" GPU, "Ts*" board
shape = { type = "sigmoid", start = 75.0, end = 100.0, min = "0%", max = "60%", steepness = 8.0 }
hysteresis = 3.0
slew_rate = "6%"        # per second, rising
fall_slew_rate = "2%"   # per second, falling
smoothing = 10.0
idle = "minimum"        # at 0 %: "system" (default), "minimum" or "off"

[update]
check = true            # daily check for new releases on GitHub
```

Sections from older versions (`[sentry]`, `[[alert]]`) are ignored.

</details>

<details>
<summary><b>The heartbeat and Pulse's footprint</b></summary>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/img/menubar-beats-dark.png">
    <img src="assets/img/menubar-beats-light.png" alt="Pulse dot and heartbeat frames at rest and at the peak of a beat, from cool to hot" width="560">
  </picture>
</p>

By default the icon beats only when the Mac is warm (CPU above 65 °C), from 40 to 120 beats per minute. At rest it stays still and costs nothing. *Always* costs about 2–3 % CPU, because macOS redraws the menu bar item for every display. The heartbeat stops while the screens sleep, in Low Power Mode, with Reduce Motion, and when the temperature guard engages.

At rest, the app uses about 0.1 % CPU and 20 MB. With a curve active, the service uses about 0.3 % CPU at the default 2 s pace (0.14 % at 5 s). On *Auto*, it reads the sensors only when the app asks.

</details>

### Command reference

| Command | What it does |
|---|---|
| `pulse` (live) or `pulse status [--watch]` | Temperatures, fans, memory and swap, profile, curve, power, battery, safety, other fan apps |
| `pulse profile [auto\|silent\|balanced\|performance\|<curve>]` | List the profiles, or switch |
| `pulse curve list\|show\|set\|delete` | Manage your own curves (`set --dry-run` previews) |
| `pulse fan set <rpm\|%> [--fan N] [--force]` / `pulse fan auto` | Hold the fans at a speed / back to macOS |
| `pulse stress [<profile>…] [--load s] [--cool s] [--settle s] [--cpu-only] [--csv file]` | Stress test one or more profiles and compare them |
| `pulse battery [limit <80\|70-80\|off>\|charge\|discharge\|adapter\|charging]` | Battery level and times, charge limit and manual control. On Macs whose SMC gives no charging control (macOS 27), Pulse shows the limit set in System Settings › Battery › Charging and refuses its own |
| `pulse config [interval\|battery-interval\|follow-app] [value]` | Show or change the service's settings |
| `pulse service install\|uninstall\|restart\|status\|logs` | Manage the fan service |
| `pulse doctor [--test-fans] [--keys]` | Diagnostic report for bug reports |

Commands that show something accept `--json`. Add `--help` to any command for its options.

## For developers

Contributions are welcome. [CONTRIBUTING.md](CONTRIBUTING.md) explains the workflow: a branch per change, a pull request into `dev` titled like a commit, and releases from `dev` into `main`. [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) explains where the code of each part lives, why, and how to make common changes.

<details>
<summary><b>Build from source</b></summary>

Requires Xcode 26 or later (the Command Line Tools alone lack SwiftUI's macros).

```console
$ git clone https://github.com/fstormacq/pulse && cd pulse
$ make app                     # dist/Pulse.app, with pulse and pulsed inside
$ open dist/Pulse.app
$ make test                    # both packages
$ make help                    # every target
```

Command line only: `swift build -c release && sudo .build/release/pulse service install`. A build from source is version `0.0.0-dev`: it never offers updates and never replaces a released service.

</details>

<details>
<summary><b>Architecture at a glance</b></summary>

```
Pulse.app (SwiftUI + AppKit status item) ─┐
pulse CLI ────────────────────────────────┼─ XPC ─▶ pulsed (root LaunchDaemon) ─▶ AppleSMC
                                          │          ├─ PolicyEngine: curves, shapes, smoothing, safety
                                          │          └─ /etc/pulse/config.toml
```

- `Sources/`: the core package: SMC access, policy engine, daemon, XPC protocol and client, CLI.
- `App/`: the menu bar app, a separate SwiftPM package (open `App/Package.swift` in Xcode).
- Details, tests and tools: [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md). Roadmap: [docs/ROADMAP.md](docs/ROADMAP.md). Design notes and history: [docs/PLAN.md](docs/PLAN.md) and [the 1.x roadmap](docs/archive/ROADMAP-1.x.md). All three are in French.

</details>

## Built on smctl

Pulse started as a fork of [**smctl**](https://github.com/leaperone/smctl) by harryisfish and contributors (MIT). From smctl, Pulse kept the SMC layer, the foundations of the curve engine and the safety guard, and battery control. Pulse 2.0 removed smctl's alerts, display (DDC) control, Sentry reporting, and the `sensors`, `power` and `debug` commands, and rewrote the command line and split the daemon into smaller files. Pulse is developed independently. It still picks up useful smctl changes, one at a time. smctl's original notes are in [docs/smctl](docs/smctl/README.md).

## License

[MIT](LICENSE). © 2026 Florian Stormacq, and © 2026 harryisfish and the smctl contributors.
