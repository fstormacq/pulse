# Pulse architecture

Where the code of each part of Pulse lives, why it is split that way, and how to make the most common changes. For the contribution workflow (branches, pull requests, releases), see [CONTRIBUTING.md](../CONTRIBUTING.md).

## The big picture

```
 Pulse.app (menu bar)          pulse (CLI)
 App/Sources/PulseUI           Sources/pulse
        │                            │
        └──────── XPC ───────────────┘          unprivileged clients
                   │  PulseClient (DaemonClient) ↔ PulseProtocol (DTOs)
                   ▼
            pulsed (root LaunchDaemon)
            Sources/pulsed → PulseDaemonCore
             ├─ PolicyEngine: curves, smoothing, safety guard, battery policy
             ├─ /etc/pulse/config.toml
             └─ SMCCore ──IOKit──▶ AppleSMC (sensors, fans)
```

Three programs, one source of truth:

- **`pulsed`** is the only process that writes to the hardware. It runs as root, kept alive by launchd, installed one of two ways (see [Installing the service](#installing-the-service)). It reads the sensors on a timer, runs the active fan curve, writes the fans, and enforces the safety guard. It owns `/etc/pulse/config.toml`.
- **`pulse`** (the CLI) and **Pulse.app** are clients. They ask the daemon over XPC (mach service `com.stormacq.pulse.service` for the app's install, `com.stormacq.pulse.daemon` for the classic one) and never write to the SMC themselves. Without a daemon, the app falls back to reading the sensors directly, read-only, which needs no privileges.
- **The config file** is the single source of truth for curves and settings. The app and the CLI change it through the daemon, which validates every change before saving it. A user can also edit it by hand or over SSH.

Why a root daemon: writing to the SMC needs root, and a fan left in manual mode by a crashed process would stay there. A small root service that launchd restarts, that hands the fans back to macOS on every exit path, and that validates every request is the smallest privileged surface.

## Two Swift packages

| Package | Path | Platforms | Contents |
|---|---|---|---|
| **Core** | `Package.swift`, `Sources/`, `Tests/` | macOS 14+ | The SMC layer, the policy engine, the daemon, the XPC protocol and client, the CLI. Builds with the Command Line Tools. |
| **App** | `App/Package.swift`, `App/Sources/`, `App/Tests/` | macOS 26+ | The menu bar app and its tools. Depends on the core package. Needs Xcode 26 (SwiftUI macros). |

The split keeps the CLI and the daemon on macOS 14 and buildable without Xcode, while the app uses the latest SwiftUI. Open `App/Package.swift` in Xcode to work on the app; there is no `.xcodeproj`.

## Core package: `Sources/`

Modules are listed from the bottom of the dependency graph to the top.

### `ProductIdentity`: names and the version

| File | What |
|---|---|
| `ProductIdentity.swift` | Every product-specific name: CLI and daemon names, mach service, LaunchDaemon and helper paths, config path, log subsystem, GitHub and Homebrew names. |
| `PulseVersion.swift` | The version, `0.0.0-dev` in the repository. `scripts/set-version.sh` writes the real one for a release build. |

**Why**: smctl's code refers to these constants instead of literals, so Pulse could rename everything (the old smctl names → `pulse`, `com.stormacq.pulse.*`) by editing one file.

### `PulseLauncherCore` and `pulse-launcher`: the stable launcher

| File | What |
|---|---|
| `PulseLauncherCore/Launcher.swift` | Copies `pulsed` out of the app into a root-only directory (0700, checked for owner, mode and links), checks the copy's signature against the pinned requirement (strict, every architecture), and returns it for `execv`. No dependency but the system. |
| `pulse-launcher/main.swift`, `LauncherPin.swift` | The program `SMAppService` runs: the plan from `ProductIdentity`, logging (`os_log`, category `launcher`), `execv`. Not root: a dry run, used by `build-app.sh`. `LauncherPin` holds a placeholder that refuses everything; `scripts/signing/build-launcher.sh` writes the certificate's hash instead. |

**Why**: macOS pins the cdhash of the program it approved, and Pulse has no Team ID for a stabler requirement. Any change to that program means a new approval for every user. The launcher is that program, and it never changes: the committed binary (`packaging/launcher`) is copied into every release as is. See [Installing the service](#installing-the-service).

### `SMCCore`: talking to the hardware

| File | What |
|---|---|
| `SMCConnection.swift` | The IOKit connection to `AppleSMC`: read and write a key. Implements `SMCWriteBackend`. |
| `SMCBackend.swift` | `SMCBackend` / `SMCWriteBackend` protocols (faked in tests), write retries and verified writes. |
| `SMCParamStruct.swift`, `SMCDataDecoder.swift`, `FourCharCode.swift` | The kernel structure layout and the SMC data types (`flt`, `ui8`, `fpe2`…). |
| `KeyCatalog.swift` | Which keys exist on this Mac (fans, charging control groups), probed at runtime against a data table. |
| `FanControl.swift` | `FanController`: manual and automatic modes, the unlock path (direct, or the `Ftst` gate on M3/M4 MacBooks), with timing tuned for asynchronous SMC writes. |
| `SensorSnapshot.swift` | `SensorReader`: one snapshot of every temperature, fan and power key. |
| `PowerStatus.swift` | Thermal pressure and power source. |

**Why**: everything that depends on Apple's undocumented SMC interface is here, behind protocols, so the rest of the code can be tested without hardware and a macOS change has one place to land.

### `PolicyEngine`: decisions, without side effects

| File | What |
|---|---|
| `FanCurveSpec.swift` | A curve as data: points or shape, sensors, hysteresis, rise and fall rates, smoothing, idle behaviour, validation. The built-in presets (`FanCurvePresets`: silent, balanced, performance) and reserved names. A preset changed by the user is saved in the config file as a curve with the preset's name; if that curve is invalid, the original runs. |
| `FanCurveShape.swift` | The shapes (linear, sigmoid, exponential, logarithmic, steps) as normalized functions, compiled to ~32 points, and `FanSpeedRange` (% ↔ RPM for one fan). |
| `PolicyEngine.swift` | `FanCurveEngine` (aggregation, smoothing, hysteresis, rate limiting), `FanSafetyGuard`, and the battery and sleep state machines (from smctl). |

**Why**: pure functions of their inputs and a clock (`PolicyClock`). The daemon runs them on real readings; the app runs the same code to draw a live preview of a curve being edited (`CurvePreview`). Every behaviour of a curve is unit-tested here, without a daemon.

### `PulseProtocol`: the XPC contract

| File | What |
|---|---|
| `PulseProtocol.swift` | `PulseDaemonXPCProtocol`, the one XPC protocol of the daemon, and `TelemetryDTO`, the one-call snapshot the app polls: the shared sample (`sampleID`, `nextSampleAt`, `smoothedGroups`, `memory`) and `pollDelay`, when a client asks again. |
| `PulseMemory.swift` | Memory, swap and memory pressure (`host_statistics64`, `vm.swapusage`, `kern.memorystatus_vm_pressure_level`). No privileges needed: the daemon reads them with each sample, and the app and `pulse status` read them directly without a daemon (or from an older one). |
| `DaemonProtocol.swift` | The DTOs shared by the CLI and the app (ping, fans, battery…) and the version comparison (`PulseProtocolInfo`). |
| `DaemonService.swift` | `DaemonServiceKind`: whether `pulsed` runs as the app's service or as a classic install. |

Every method takes and returns JSON-encoded `Data` (`PulseXPCCoding`), so adding an optional field never breaks an older client or daemon. Keep it that way: new fields are optional, or decoded with `decodeIfPresent`.

### `PulseClient`: shared client code

| File | What |
|---|---|
| `DaemonClient.swift` | The XPC connection, a blocking `call` with a timeout, and the version checks (daemon older than the client, newer release available). |
| `PulseDaemonClient.swift` | Pulse's calls on that connection. |
| `PulseSystemInfo.swift` | Sensor groups (CPU `Tp*`, GPU `Tg*`, board `Ts*`) and summaries (with the daemon's smoothing when it sends it); `ReadingRounding`, the steps both clients round readings to; detection of other fan apps. |
| `PulseStress.swift` | The stress test engine (CPU and Metal load, sampling, summary), used by `pulse stress` and the app. |
| `PulseUpdates.swift` | `InstallChannel` (cask, formula, download, source) and `DaemonUpdateDecision` (when to replace the daemon). |
| `DaemonEndpoint.swift` | Which install a client talks to (the app's service when launchd has it loaded, else the classic one), `DaemonInstallations` (what is installed, for `doctor`, `service status` and `service install`), and `LaunchdJobInfo` (`launchctl print`, to explain a service that does not answer). |

**Why**: everything the CLI and the app both need, so they behave the same.

### `PulseDaemonCore` and `pulsed`: the daemon

| File | What |
|---|---|
| `Config.swift` | `DaemonConfig` and the other `…Config` structs, with lenient decoding, and reading and atomic writing of `/etc/pulse/config.toml` (`DaemonConfig.load`, `write`, `TOMLFormat`). |
| `Daemon.swift` | `PulseDaemon`: the state behind its queue, timers, the daily update check, ping and status, SMC reads, power notifications, and the hand-back of the hardware on exit. |
| `Battery.swift` | The battery side: charge limit, charging and adapter control, foreground discharge, sleep and wake. Its own state lives in `BatteryRuntime` (`daemon.battery`). |
| `Fans.swift` | The fan side: manual targets, auto, profiles, the 1 Hz tick, the safety guard, the reconciliation at start, and the fan status. |
| `FanCurves.swift` | The fan curve runtime: compiling shapes, running the active curve at each read, the write dead band, handing fans back to macOS at 0 %, curve management and telemetry. |
| `Sampling.swift` | The configurable sensor interval (1–5 s, slower on battery, every second near the safety ceiling), and the shared sample: the one read every client is served (see below). |
| `FanLease.swift` | The app's fan lease: curves pause (fans back to macOS, saved profile kept) when the last app holding a lease disconnects, and at start until the app reconnects, when `[fan] follow_app` is set (`pulse config follow-app`). Also puts back what a stress test or `doctor --test-fans` replaced (the profile, still paused if it was, or speeds set by hand) when the test or its connection ends, and the profile at start (`[fan] restore_profile`). |
| `AppService.swift` | The app's service: removes the classic install when it starts (`ClassicInstallMigration`), restarts on request after an app update (`restartService`), links `/usr/local/bin/pulse` to the app's CLI (`installCommandLineTool`). |
| `XPCService.swift` | `XPCService`, which implements every method of `PulseDaemonXPCProtocol`, write authorization, and the listener delegate that owns what a connection holds. |
| `CodeSignPolicy.swift` | Client authorization: same Team ID for Developer ID builds; without a Team ID (Pulse's case, self-signed or ad hoc), writes are allowed to root and administrator accounts. |
| `PowerSourceTimeEstimate.swift` | Time to empty and to full, from the system's power source. |
| `pulsed/main.swift` | A logic-free entry point: decides the install kind from its arguments, removes a classic install first if it is the app's service, then starts `PulseDaemon` and listens on that kind's mach service. |

At every sensor read, the daemon: reads a snapshot → checks the safety guard → runs the active curve for each fan (`FanCurveEngine`) → writes a fan only when the target moved enough (the dead band) or macOS took the fan back. Stopping or being uninstalled hands the fans back to macOS (SIGTERM hook); after a crash, launchd restarts the daemon and the reconciliation at start hands back any fan left in manual mode that no curve should drive.

**One read, many readers.** The daemon is the only one to read the sensors, on its own clock, and every client is served the last read (`SharedSample`) until the next: `pulse status --watch`, the menu bar and the popover show the same numbers, never two reads taken at different moments.

- A tick reads the sensors when a curve or the safety guard needs them, or while a client has asked in the last two intervals (plus 1.5 s). In auto with no client, nothing is read.
- A request never reads, unless the sample is older than an interval and a second (no tick has read since): it then reads, and the next tick comes one interval after it.
- The sample carries temperatures, fans, power, memory and each group's average and maximum smoothed over 5 s (`TelemetryDTO.smoothingSeconds`), computed once. A curve's own tick skips power and memory; the first request completes the sample.
- Telemetry tells when the next read is (`nextSampleAt`, the first fire of the 1 Hz timer an interval after the last read). Clients ask 150 ms after it (`pollDelay`), and again 250 ms later if that read is late.
- Both clients round with `ReadingRounding` (whole degrees and percents, 10 RPM, tenths of a watt below 10 W, tenths of a gigabyte). The menu bar keeps the rounded values, so it redraws only when a digit changes.
- An older daemon sends none of this: clients then poll at its interval and read memory themselves, and the app smooths the menu bar itself.
- `log stream --level debug --predicate 'category == "sampling"'` shows each read and each sample served, with the client's pid. `scripts/shared-sample-check.sh` checks it all on a real Mac.

**The fan lease.** The app, while it runs, holds a lease over its XPC connection (`setFanLease`). When the connection ends, whatever the cause (quit, crash, `kill -9`, the app trashed), the daemon's `invalidationHandler` drops the lease, and when no holder is left it hands every fan back to macOS without touching the saved profile: the pause is the runtime override `runtimeFanProfile = "auto"`. Taking the lease again resumes the curve. Telemetry reports the lease per connection (`TelemetryDTO.fanLease`), so the app notices a new connection (daemon restarted or upgraded) and takes it again; an older daemon has no `fanLease`, and the app then never sends the method. The CLI never takes a lease, and with *Keep curves running when Pulse is closed* the app gives it up (`follow_app = false`): curves then run without the app, as before.

### `pulse`: the CLI

The command tree is flat: `status` (the default: plain `pulse` in a terminal is `status --watch`, piped a single reading), `profile`, `curve`, `fan`, `stress`, `battery`, `config`, `service`, `doctor`.

| File | What |
|---|---|
| `PulseCLI.swift` | The root command (ArgumentParser), the shared helpers (`CLIJSON`, daemon error mapping), and `main()`, which installs the daemon auto-update hook. |
| `StatusCommand.swift` | `pulse status`: the overview, `--watch` (plain `pulse` in a terminal), `--json`. |
| `ProfileCommand.swift` | `pulse profile`: list or switch profiles. |
| `CurveCommands.swift` | `pulse curve list|show|set|delete`, and `pulse stress`. |
| `FanCommands.swift` | `pulse fan set` and `pulse fan auto`. |
| `BatteryCommands.swift` | `pulse battery` and its subcommands (limit, charge, discharge, adapter, charging). |
| `ConfigCommand.swift` | `pulse config`: interval, battery-interval, follow-app. |
| `ServiceCommands.swift` | `pulse service install|uninstall|restart|status|logs`, and the hidden `service plist`. |
| `DoctorCommand.swift` | `pulse doctor`: the diagnostic report for bug reports. |
| `DaemonAutoUpdate.swift` | Replaces an older classic daemon through `sudo` on the first command in a terminal. Never the app's service: the app restarts it itself. |

`pulse service install` copies the `pulsed` found next to the CLI (following symlinks, so Homebrew's `bin` and the app's `Contents/Helpers` both work) into `/Library/PrivilegedHelperTools/` and registers the LaunchDaemon. It refuses while the app's service is loaded. The hidden `pulse service plist [--app-service]` prints either install's property list; `build-app.sh` uses it.

## App package: `App/Sources/`

| Target | What |
|---|---|
| `PulseApp` | The executable: `PulseApp.swift` wires the store, the status item, settings, automation and notifications. |
| `PulseUI` | Everything else, as a library so tests and tools can use it. |
| `PulseSnapshots` | Renders every screen with sample data to PNG files, light and dark. |
| `PulseBench` | Measures the app's CPU and memory with the real status item and windows. |
| `PulseLiveCheck` | Runs the curve editor's save path against the installed daemon, then cleans up. |

### `PulseUI/Model`: state and logic

| File | What |
|---|---|
| `PulseStore.swift` | The app's state: polls the daemon just after each of its reads (`nextSampleAt`), keeps a short history, exposes profiles, runs user actions. Observable, main actor; blocking calls run detached. |
| `PulseService.swift` | The `PulseService` protocol: `DaemonPulseService` (XPC) and `DirectSensorService` (read-only fallback). |
| `SampleService.swift` | An in-memory `PulseService` with Mac mini readings, for tests, previews and snapshots. |
| `UpdateCenter.swift` | New releases, and the app's service after an upgrade: when it runs another version than this copy of Pulse, the app asks it to restart, once, without a prompt. |
| `ServiceInstaller.swift` | `ServiceRegistrar`, the protocol over `SMAppService.daemon` (faked in tests and snapshots), the bundled helpers, the `pulse` link, launch at login. |
| `ServiceSetup.swift` | The service's status as the user sees it (`ServiceStatus`: not installed, waiting for approval, starting, not responding, running), and the actions: install or move after an explanation, approve again, uninstall, restart, link the `pulse` command through the service. |
| `CurveDraft.swift`, `CurveEditorModel.swift`, `CurvePreview.swift`, `CurveNaming.swift`, `CurveSummary.swift`, `FanRangeNote.swift` | The curve editor: an editable copy of a curve with undo, chart interactions, the live preview computed with `PolicyEngine`, names and plain-language summaries. |
| `CurveAssistant.swift` | The guided creation of a curve: its four steps and their answers, applied to a `CurveEditorModel`. Nothing is saved before `finish`. |
| `Automation.swift`, `AutomationController.swift` | Rules that switch the profile (apps open, Low Power Mode, battery, adapter) and the system signals they watch. |
| `SafetyAlerts.swift` | Notifications when the safety guard engages and releases. |
| `StressTest.swift` | The stress test sheet's model and the previous run per curve. |
| `AppSettings.swift`, `SettingsNavigation.swift` | Menu bar preferences, settings navigation. |

### `PulseUI/Views` and the menu bar

| File | What |
|---|---|
| `StatusItemController.swift` | The menu bar item and popover, in AppKit (`NSStatusItem`, `NSPopover`). SwiftUI's `MenuBarExtra` redrew the item at every update (~3.6 % CPU at idle). |
| `MenuBarRenderer.swift` | Draws the menu bar image: icon, heartbeat, stacked or inline readings. |
| `PopoverView.swift`, `UpdateNotices.swift` | The popover: notices, temperatures, fans, history, profiles. |
| `SettingsView.swift` | The settings window and its panes: General, Curves, Automation, Service, About. |
| `CurvesSettings.swift`, `CurveEditor.swift`, `CurvesChart.swift`, `CurveSettingsForm.swift`, `InfoButton.swift` | The Curves pane and editor. |
| `AutomationSettings.swift`, `SamplingSettings.swift`, `StressTestSheet.swift` | Other panes and sheets. |
| `ServiceExplainer.swift` | The window shown before macOS is asked anything: why the service needs approval, what it does, what macOS shows next, how to remove it. Continue or Cancel. |

**Performance rule**: views read only what they show, the store assigns a property only when its value changed, and closed windows release their views. `PulseBench` checks all three.

## Installing the service

Two installs exist, with their own launchd labels and mach services, so they never collide:

| | Pulse.app's service | Classic |
|---|---|---|
| Installed by | `SMAppService.daemon` (`ServiceSetup`), approved once in System Settings › Login Items | `sudo pulse service install` (the `pulse-cli` formula; Pulse.app up to 1.2) |
| Label and mach service | `com.stormacq.pulse.service` | `com.stormacq.pulse.daemon` |
| Runs | `Contents/MacOS/pulse-launcher`, which checks and `execv`s a copy of `Contents/Helpers/pulsed` in `/Library/PrivilegedHelperTools/com.stormacq.pulse.service/` | `/Library/PrivilegedHelperTools/com.stormacq.pulse.daemon` |
| Updated by | the app: it asks the service to restart (`restartService`), launchd starts the launcher again, which runs the new `pulsed`. No password, no new approval. | the CLI (`DaemonAutoUpdate`, through `sudo`) |
| Removed by | **Settings › Service › Uninstall…** (`unregister`, no password) in the copy of Pulse that installed it, or trashing the app | `sudo pulse service uninstall` |

Clients connect to the app's service when launchd has it loaded, otherwise to the classic one (`DaemonEndpoint`). Only one runs at a time: the app's service, when it starts as root and before it touches the SMC, boots the classic job out (which hands the fans back on SIGTERM) and deletes its files, keeping `/etc/pulse`; `pulse service install` refuses while the app's service is loaded. An app that finds a classic daemon offers to move it (one approval).

macOS also records where Pulse was when it was first registered, with the cdhash of that build. It then accepts any build at that place, and that exact build anywhere else. An updated Pulse at another place gets "Operation not permitted" for the service and for *Open at login*. Deleting the first copy is not enough at once, because macOS only drops its record when it cleans its list. On macOS 27.3 this was seen about a minute after a restart, and the service could then be installed from the other place. `ServiceRefusal` tells the user what to do.

macOS pins the launcher's cdhash: if it changes, the service stops with `spawn failed` (exit 78, "needs LWCR update") while `SMAppService` still says enabled. The app shows that as *not responding* and offers to approve it again (unregister, then register). That is why the launcher is committed and never rebuilt by accident. Signing is in [CONTRIBUTING.md](../CONTRIBUTING.md#signing).

## Configuration

`/etc/pulse/config.toml` is read by the daemon at start and on `reloadConfig`, and written by it after each change, atomically (write to a temporary file, then rename). If the file fails to parse, the daemon runs on the defaults and never overwrites the file: it refuses a new profile, curve, charge limit or interval until the file is fixed, while *Auto* and the safety guard still hand the fans back to macOS. The TOML mapping is in `Config.swift` (`DaemonConfig`, `FanConfig`, `FanCurveConfig`, `FanShapeConfig`). A round-trip test covers the serializer.

## Tests

| Target | Covers |
|---|---|
| `Tests/PolicyEngineTests` | Curves, shapes, the safety guard, battery and sleep state machines. |
| `Tests/SMCCoreTests` | Decoding, struct layout, write retries, fan unlock and the `Ftst` gate, on fake backends. |
| `Tests/PulseDaemonCoreTests` | The daemon on a fake SMC: curves, persistence, safety guard, config compatibility. |
| `Tests/PulseProtocolTests` | DTO compatibility between versions, version comparison. |
| `Tests/PulseClientTests` | Client coding, stress test summary, sensor groups, update decisions, which install to talk to. |
| `Tests/PulseLauncherCoreTests` | The launcher's checks without root: an Apple-signed binary stands in for `pulsed`, with requirements it does or does not satisfy, corrupted copies, links, open directories. |
| `Tests/pulseTests` | CLI output and options, `doctor`, install paths, the daemon auto-update rules. |
| `App/Tests/PulseUITests` | Store, editor, automation, updates, notices, help document, on `SampleService`. |

`make test` runs both packages. CI runs them on every pull request, on macOS runners without SMC access, so tests must never need real hardware.

## Build, release and distribution

| Path | What |
|---|---|
| `Makefile` | Entry points: `build`, `test`, `check-docs`, `app`, `package`, `next-version`, `notes`, `tap`, `release`. `make help` lists them. |
| `scripts/build-app.sh` | Builds `dist/Pulse.app`: the app with `pulse` and `pulsed` in `Contents/Helpers`, the launcher and the service's property list, signed with the release or development certificate (ad hoc without one, and then without the service). |
| `scripts/signing/`, `packaging/launcher/` | The signing identities, the launcher's build and check, and the committed release launcher (see [CONTRIBUTING.md](../CONTRIBUTING.md#signing)). |
| `scripts/set-version.sh`, `scripts/next-version.sh`, `scripts/release-notes.sh` | The version for a build, the next version from the commits, the release notes. |
| `scripts/package.sh` | The release assets and their checksums in `dist/release/`. |
| `scripts/check-docs.py` (`make check-docs`) | Checks the docs against the code: every `pulse …` command and option they show exists in the built CLI, and every relative link and anchor leads somewhere. Run by the **Docs** check on every pull request. |
| `scripts/readme-images.sh` (`make readme-images`) | Regenerates the README's screenshots, light and dark, from `PulseSnapshots`, and checks that each has both versions. |
| `scripts/update-tap.sh`, `packaging/homebrew/` | The cask and formula templates, rendered into the tap for a version. |
| `.github/workflows/pr-dev.yml` | Pull requests into `dev`, and into any other branch but `main` (stacked pull requests): the tests of both packages, the only ones a change gets (skipped for documentation only). Required only by `dev`. |
| `.github/workflows/pr-title.yml` | Pull requests into any branch but `main`: checks that the title follows the commit convention. Required only by `dev`. |
| `.github/workflows/pr-main.yml` | Pull requests from `dev` into `main`: builds the release assets once, as a preview. |
| `.github/workflows/release.yml` | Every push to `main`: publishes the preview's assets and updates the tap, without rebuilding. |
| `scripts/hardware-campaign.sh`, `scripts/handback-check.sh`, `scripts/shared-sample-check.sh`, `scripts/install-check.sh`, `scripts/campaign/`, `scripts/test-safety-notification.sh`, `scripts/gamemode-probe.sh` | Hardware tests and probes, run by hand on a real Mac. |

Pulse is signed with a self-signed certificate, without an Apple Developer account, and is not notarized. The Homebrew cask removes the quarantine attribute after installing, so Gatekeeper does not block the app. The running daemon keeps the `pulsed` it started with, which is why the app restarts its service after an upgrade (`UpdateCenter`) and the CLI replaces a classic one (`DaemonAutoUpdate`).

## How to…

### Add a CLI command

Add a `ParsableCommand` in a file of `Sources/pulse/` (a new `…Command.swift` file for a new top-level command) and register it in its parent's `subcommands`, the root one in `PulseCLI.swift`. Support `--json` with `CLIJSON`. If it needs the daemon, call it through `DaemonClient` and wrap the call in `withDaemon`. Test argument parsing and output in `Tests/pulseTests`.

### Add a daemon method

1. Add the method to `PulseDaemonXPCProtocol` and its request/response DTOs to `PulseProtocol.swift`, all fields optional or with defaults.
2. Implement it in `XPCService.swift`, with `authorizeWrite()` first if it changes anything, then the logic on `PulseDaemon` (on its queue, in the file of its subsystem).
3. Expose it in `PulseDaemonClient.swift`, then in the CLI and, for the app, in `PulseService` (and `SampleService`).
4. Test the daemon side in `Tests/PulseDaemonCoreTests` and the coding in `Tests/PulseProtocolTests`.

An older daemon does not have the new method: the client gets an error, which the app and the CLI must handle (the daemon updates itself shortly after an upgrade, but not instantly).

### Add a field to the config

Add it to the matching `…Config` struct with a default, decoded with `decodeIfPresent`, so older files keep loading. Add it to the serializer (`DaemonConfig.write` in `Config.swift`) and extend the round-trip tests in `Tests/PulseDaemonCoreTests`. Document it in the README's configuration section.

### Add a curve setting or a preset

Curve settings live in `FanCurveSpec` (validated there), are mapped to TOML in `FanCurveConfig`, used by `FanCurveEngine`, and edited in the app through `CurveDraft` and `CurveSettingsForm`. Presets are in `FanCurvePresets`; their numbers also appear in the README and `docs/HELP.md`, which `HelpDocumentTests` checks.

### Change something in the app's UI

Change the view and its model, add or update a case in `PulseSnapshots`, render it (`swift run --package-path App PulseSnapshots /tmp/shots`) and look at both appearances. Run `PulseBench` if the change touches polling or a view that stays alive while closed.

### Rename the product or change an identifier

Edit `Sources/ProductIdentity/ProductIdentity.swift` only. Changing the mach service or paths needs a reinstall of the daemon, and old paths go into `legacyLaunchDaemonPlistPaths` so `service uninstall` cleans them up.

## Relationship with smctl

Pulse started as a fork of [leaperone/smctl](https://github.com/leaperone/smctl) (version 0.2.4) and is now developed independently: it no longer merges smctl's `main`. Pulse 2.0 removed smctl's alerts, display (DDC) control, Sentry reporting and its `sensors`, `power` and `debug` commands, renamed the modules and split the daemon, so regular merges are not worth it. What remains from smctl is the SMC layer, the curve engine and safety guard foundations, and battery control.

- **Change the inherited files freely** when that gives the simplest code. Put a new feature in the file of its subsystem, or in a new file when it stands on its own.
- **Pick up smctl changes one at a time.** Now and then, look at what smctl has done since the last check and bring over what helps Pulse:

  ```console
  $ git remote add upstream https://github.com/leaperone/smctl.git   # once
  $ git fetch upstream && git log --oneline 7e05b90..upstream/main
  $ git cherry-pick <commit>      # or port it by hand
  ```

  Last checked: smctl `7e05b90` (2 December 2026), nothing taken. Update this line after each check.

- **Keep the credit.** smctl's copyright stays in `LICENSE`, as the MIT license requires, and the README says what Pulse is built on.

## Further reading

- [docs/HELP.md](HELP.md): what each setting does, for users.
- [docs/ROADMAP.md](ROADMAP.md): what remains to do and to check after 2.0. [docs/PLAN.md](PLAN.md) and [docs/archive/ROADMAP-1.x.md](archive/ROADMAP-1.x.md): the technical choices up to 1.3, the step-by-step plan and its journal. All in French.
- [docs/smctl/](smctl/README.md): smctl's original README, design, research and field notes (mostly in Chinese), kept for reference.
