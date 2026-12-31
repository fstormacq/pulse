# Pulse help

What each setting does to your fans, and what to do when something looks wrong.

- [How Pulse drives the fans](#how-pulse-drives-the-fans)
- [Profiles](#profiles)
- [Reading a curve](#reading-a-curve)
- [Response settings](#response-settings)
- [Sensor refresh](#sensor-refresh)
- [Automation](#automation)
- [Temperature limit](#temperature-limit)
- [Updates](#updates)
- [If something looks wrong](#if-something-looks-wrong)

## How Pulse drives the fans

A small background service, installed from **Settings › Service**, reads the temperature sensors and sets the fan speed. The app and the `pulse` command only talk to it.

**When Pulse is closed**, macOS drives the fans. Quitting Pulse hands them back at once; if Pulse crashes or is force quit, the service notices that it is gone and does the same. Your profile is kept: it resumes when you open Pulse again, and `pulse status` shows it as paused meanwhile.

To keep your curve running without the app (on a Mac you mostly reach over SSH, for example), turn on **Settings › Service › Keep curves running when Pulse is closed**. From Terminal, `pulse config follow-app off` does the same and `pulse config follow-app on` turns it back; `pulse config follow-app` and `pulse status` show the current choice. While Pulse is open, its setting wins. Profiles chosen only with the `pulse` command, on a Mac where the app has never run, always keep running.

If Pulse or the service stops in the middle of a stress test, the profile the test replaced comes back, not the one under test.

If the service is killed, launchd restarts it. It then hands back any fan left under control, and waits for Pulse before running your curve again (unless curves keep running when Pulse is closed).

Speeds are in **percent of each fan's own range**: 0 % is its slowest spinning speed, 100 % its fastest. The same curve therefore suits a Mac mini and a MacBook Pro with two different fans.

On **Auto**, macOS drives the fans exactly as it would without Pulse.

## Profiles

| Profile | Behaviour | Follows | Ramp |
|---|---|---|---|
| **Auto** | macOS decides. Pulse only shows the readings. | – | – |
| **Silent** | Stays quiet as long as it can, then ramps up late and fast. | the hottest sensor | 80–105 °C |
| **Balanced** | Calm at rest, a clear rise around 80 °C. | the hotter of the CPU and GPU (averages) | 60–100 °C |
| **Performance** | A straight ramp that cools early, for sustained work. Never below 10 %. | the hotter of the CPU and GPU (averages) | 55–90 °C |

You can change a preset directly in **Settings › Curves**. It is then marked *Modified*, and **Reset to Default** brings back the original. A preset can't be renamed or deleted. In Terminal, the same actions are `pulse curve set balanced --start 58` and `pulse curve reset balanced`.

## Creating a curve

Click **+** in **Settings › Curves**. Pulse asks four questions, with the curve and its description in view at each step:

1. **Shape**: how the fan speeds up, and at which temperatures the ramp starts and ends.
2. **Sensors**: the CPU, the GPU, or both.
3. **Response**: which temperature the curve follows, and how fast the fan may change speed. **Advanced…** gives the exact values.
4. **Name**: then **Create**, or **Create & Activate** to use it right away.

Nothing is saved before the last step. To start from an existing curve, right-click it and choose **Duplicate**.

## Reading a curve

Left to right is temperature, bottom to top is fan speed. Below the first handle the fan runs at the curve's floor; above the last one, at its ceiling.

Drag the two handles to move where the ramp starts and ends, and the floor or ceiling. The **shape** sets how the speed climbs in between:

- **Linear**: steady.
- **S-curve**: calm, then a clear rise in the middle.
- **Exponential**: quiet for longer, then fast.
- **Logarithmic**: reacts early, then levels off.
- **Steps**: plateaus.
- **Points**: free points you place yourself.

**Steepness** is how abrupt the ramp is between its two handles. Low: the speed changes gradually across the whole range. High: little change near the ends and a quick rise in the middle (S-curve), or early (logarithmic) or late (exponential).

The live marker shows the current temperature and the speed the curve asks for. The faint lines are the presets, for reference.

## Response settings

**Sensors.** Which temperatures drive the curve. CPU and GPU are the chip's hot spots; they react fastest to load. Unchecking everything uses every sensor.

**What the curve follows.** The checked sensors are turned into one temperature, in one of three ways:

- **Hottest group**: Pulse averages each checked group, then follows the highest average. The same heat gives the same speed whether it comes from the CPU or the GPU, and one busy core doesn't rev the fan.
- **Hottest sensor**: the curve follows the warmest checked sensor, so any hot spot speeds the fan up.
- **Average**: the curve follows the mean of the groups' averages. This is the calmest choice, but a cool group hides a hot one. For example, a GPU at 80 °C next to a CPU at 60 °C counts as 70 °C.

The temperature limit below watches every sensor on its own, whatever the curve follows. In Terminal, the same setting is `pulse curve set night --use hottest-group` (or `hottest`, or `average`).

**Smoothing.** Averages the temperature over this many seconds before reading the curve, so a one-second spike (opening an app) doesn't rev the fan. Longer is quieter but reacts later to sustained load.

**Hysteresis.** Once the fan has sped up, the temperature must drop this much before it slows down again. Prevents the fan from going up and down when the temperature hovers around a step.

**Speed up and slow down.** How fast the fan may change speed, in % of its range per second. Lower values make speed changes gradual and less noticeable; *Immediate* follows the curve at once. Slowing down more gently than speeding up keeps the fan from pulsing.

**At 0 %.** What happens when the curve asks for 0 %:

- **macOS decides** (default): Pulse hands the fan back to macOS after 15 s, which usually keeps it at its quiet minimum, or stops it on a cool MacBook.
- **Minimum speed**: Pulse holds the lowest speed itself.
- **Stopped**: the fan stops completely. Experimental, and only allowed when `allow_below_minimum` is set in the configuration.

## Stress test

To tune a curve, click **Stress Test…** next to it. Pulse heats every CPU core (and the GPU, unless you pick *CPU*) for 1, 2 or 5 minutes, then records the cool-down. The charts show the CPU and GPU temperatures, the temperature the curve acts on after smoothing, and the fan speed. At the end, a summary gives:

- **CPU, steady** and **Fan, steady**: averages over the last 30 s of heating. A large ± after the fan speed means it hunts: add smoothing or hysteresis, or slow its fall.
- **Speeds up**: when the fan got 300 RPM above where it started, and the CPU temperature then. Late means the ramp starts too high, or smoothing is long.
- **Back to rest**: how long after the heat stopped the fan returned to its starting speed.

Change the curve, save it, and run the test again: the previous run is drawn faded and listed next to the new one. The test runs the saved curve, and your current profile comes back at the end, even if you stop early.

While the test runs, it owns the fan profile: the popover's profiles are locked (it shows *Stress test running* with a *Stop* button) and automation rules wait. Switching curves in the middle would not compare them anyway: the fan would start from the speed the previous curve left. If the profile changes all the same (from Terminal, for example), the test stops and the run is not kept for comparison. To compare curves, use `pulse stress` with several of them, below.

From Terminal (over SSH, for example): `pulse stress night`, or `pulse stress balanced night` to compare two curves under the same load. Each one waits for the Mac to cool back to the starting temperature first. Options: `--load`, `--cool` and `--settle` (seconds), `--cpu-only`, `--csv <file>` for every sample, `--json`.

## Sensor refresh

**Settings › General › Sensors** sets how often the service reads the sensors, from 1 to 5 seconds (2 s by default). Shorter reacts faster to heat; longer uses less energy. Readings and charts in Pulse update at the same pace.

Curves keep their character at any pace: how fast the fan may change speed is measured in real time, so a longer interval only delays the reaction a little.

On a MacBook you can choose a **slower pace on battery**. The service switches by itself when you unplug or plug in, even with Pulse closed.

Near the temperature limit the service reads every second, whatever the setting.

From Terminal: `pulse config interval 3`, `pulse config battery-interval 5`, or `pulse config battery-interval off` to drop the battery pace.

## Automation

Rules in **Settings › Automation** switch the profile on their own: while a game or app is open, in Low Power Mode, on battery or on the power adapter. A condition must hold for a few seconds before the switch, and the first rule that applies wins.

When no rule applies, Pulse goes back to the profile you chose. Picking a profile yourself always wins until the rule's condition goes away. Rules run while Pulse is open.

## Temperature limit

A safety guard watches every sensor while Pulse drives the fans. If one stays above **100 °C** (**110 °C** for the chip's hot spots), or if no sensor can be read, it hands the fans back to macOS at once. It cannot be turned off.

Pulse notifies you and keeps your profile aside. Once every sensor has stayed 5 °C below its limit for a minute (95 °C, 105 °C for hot spots), a curve profile comes back on its own. Manual fan speeds (`pulse fan set`) do not: the Mac stays on Auto until you set them again. If the guard trips again within 10 minutes, the cooling cannot keep up with this load: the Mac stays on Auto until you pick a profile again. Check the Mac's vents and the curve. Automatic rules wait until a profile runs again.

## Updates

When a new version is out, the menu bar popover says so, with the command to run in Terminal (`brew upgrade --cask fstormacq/tap/pulse`) or a link to download it. *Later* hides the notice until the next version; **Settings › About** still shows it.

After an update, Pulse restarts its fan control service with its own version the next time it starts, without asking anything; macOS has the fans for a few seconds. If the restart fails, the popover shows *The fan control service is out of date* with a *Restart Service* button. Your profile, curves and settings are kept. Coming from Pulse 1.2 or earlier, Pulse explains once, in a sheet on Settings › Service, how to move the service into Pulse; after that the popover keeps the offer. It takes one approval in **System Settings › Login Items**, and later updates don't ask again. With the command line only (`brew upgrade fstormacq/tap/pulse-cli`), the next `pulse` command in Terminal updates the service through `sudo`.

## The service and macOS

Only root can set fan speeds, so Pulse runs a small service that macOS starts for it. Installing it takes one approval: Pulse explains it first, then macOS posts an *App Background Activity* notification and asks you to turn Pulse on in **System Settings › General › Login Items**, with Touch ID or your password. **Settings › Service** shows where it stands:

- **Waiting for your approval**: turn Pulse on in Login Items (*Open System Settings* takes you there).
- **Not responding**: macOS approved the service but doesn't run it. *Approve Again…* asks once more.
- **Running, older install**: installed by Pulse 1.2 or earlier, or by `pulse service install`. *Move into Pulse…* switches to the approved service.

If you move Pulse.app to another folder, Pulse moves its service along the next time it opens, without asking again (the fans go back to macOS for about a second). If a copy of Pulse is still in the old place, that copy keeps the service.

**Uninstall…** removes only the service and keeps your curves. **Uninstall Pulse Completely…** removes everything, the app included, without a password: macOS takes the fans back, then the service deletes `/etc/pulse` and the `pulse` command, and Pulse forgets its preferences and moves itself to the Trash. If the service can't do it (an older one, or one that doesn't answer), Pulse lists the Terminal commands that finish the job and copies them for you.

## If something looks wrong

**Fans back on Auto after quitting Pulse.** That is the default: macOS takes the fans back when Pulse is closed. See [When Pulse is closed](#how-pulse-drives-the-fans) to keep curves running.

**Fans not following the curve.** Check that the service is installed and up to date in **Settings › Service** (the popover warns when it is out of date), and that no other fan app (TG Pro, Macs Fan Control, …) is running. Pulse warns when it finds one.

**Temperatures but no fan readings.** This Mac has no fan (MacBook Air). Pulse shows temperatures only.

**For a bug report**, run this in Terminal and paste the output in the issue:

```console
$ pulse doctor
```

It lists the Mac, its fans and sensors, and the service's state. `pulse doctor --test-fans` also checks that each fan obeys, then puts back your profile or the speed you had set.
