import AppKit
import PolicyEngine
import PulseUI
import PulseClient
import SwiftUI

// Renders the popover and settings with sample data to PNG files:
//   swift run PulseSnapshots <output-directory>

@MainActor
func render<V: View>(_ view: V, scheme: ColorScheme, to url: URL) async {
    // A real (off-screen) window, so AppKit-backed controls and glass draw as in the app.
    let hosting = NSHostingView(rootView: view
        .environment(\.colorScheme, scheme)
        .environment(\.rendersWithoutGlass, true)
        // The render window is never key, which would grey out prominent buttons.
        .environment(\.controlActiveState, .key)
        .background(scheme == .dark ? Color(white: 0.13) : Color(white: 0.96)))
    hosting.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
    let size = hosting.fittingSize
    let window = NSWindow(
        contentRect: NSRect(origin: NSPoint(x: -10_000, y: -10_000), size: size),
        styleMask: [.borderless], backing: .buffered, defer: false
    )
    window.appearance = hosting.appearance
    window.contentView = hosting
    window.orderFrontRegardless()
    hosting.layoutSubtreeIfNeeded()
    try? await Task.sleep(for: .milliseconds(400))
    guard let bitmap = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return }
    hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
    window.orderOut(nil)
    guard let png = bitmap.representation(using: .png, properties: [:]) else {
        FileHandle.standardError.write(Data("could not render \(url.lastPathComponent)\n".utf8))
        return
    }
    try? png.write(to: url)
    print(url.path)
}

@MainActor
func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.accessory)
    let output = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "snapshots", isDirectory: true)
    try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

    let normal = await PulseStore.preview()
    let readOnly = await PulseStore.preview(SampleService(failing: true))
    let alerts = await PulseStore.preview(SampleService(
        profile: "performance",
        conflicts: [FanControlConflict(product: "TG Pro", evidence: "process TG Pro", running: true)],
        latched: true
    ))

    let macBookPro = await PulseStore.preview(SampleService(profile: "performance", fanRanges: SampleService.macBookProFans))
    let fanless = await PulseStore.preview(SampleService(fanRanges: []))
    let editedService = SampleService()
    var editedPreset = FanCurvePresets.balanced
    editedPreset.shape?.startCelsius = 55
    try? editedService.upsert(editedPreset, activate: false)
    let edited = await PulseStore.preview(editedService)
    let stressing = await PulseStore.preview(SampleService(profile: "night"), stressTest: "Night")
    // After an upgrade to 1.0.0: the service (0.9.0) did not restart, and it has
    // seen 1.1.0 on GitHub.
    let upgradeService = SampleService()
    upgradeService.latestVersion = "v1.1.0"
    upgradeService.daemonVersion = "0.9.0"
    let upgraded = UpdateCenter(appVersion: "1.0.0", bundlePath: "/Applications/Pulse.app", channel: .cask,
                                defaults: UserDefaults(suiteName: "pulse.snapshots.updates")!,
                                restarter: { throw InstallerError("Write requests require root or an admin user.") }, fetchLatest: { nil })
    UserDefaults(suiteName: "pulse.snapshots.updates")!.removePersistentDomain(forName: "pulse.snapshots.updates")
    let updates = await PulseStore.preview(upgradeService, samples: 3, updates: upgraded)
    try? await Task.sleep(for: .milliseconds(200))

    // The service's install states.
    let approval = await PulseStore.preview(SampleService(failing: true), serviceSetup: .preview(.requiresApproval))
    let stale = await PulseStore.preview(SampleService(failing: true), serviceSetup: .preview(.enabled))
    let noService = await PulseStore.preview(SampleService(failing: true), serviceSetup: .preview(.notFound))
    let classicService = SampleService()
    classicService.service = nil
    classicService.daemonVersion = "1.2.0"
    classicService.leaseSupported = false
    let classic = await PulseStore.preview(classicService, samples: 3, serviceSetup: .preview(.notRegistered))
    // A development build next to the Pulse that installed the service.
    let otherCopy = await PulseStore.preview(SampleService(), samples: 3, serviceSetup: .preview(
        .notRegistered, home: ServiceSetup.AppHome(path: "/Users/me/pulse/dist/Pulse.app", exists: { _ in true })))

    for (name, store) in [("popover", normal), ("popover-readonly", readOnly), ("popover-alerts", alerts),
                          ("popover-macbookpro", macBookPro), ("popover-fanless", fanless), ("popover-updates", updates),
                          ("popover-stress", stressing), ("popover-approval", approval), ("popover-not-responding", stale),
                          ("popover-no-service", noService), ("popover-classic", classic)] {
        for scheme in [ColorScheme.light, .dark] {
            await render(PopoverView(store: store), scheme: scheme, to: output.appendingPathComponent("\(name)-\(scheme == .dark ? "dark" : "light").png"))
        }
    }
    // Menu bar item variants, drawn on light and dark menu bar strips.
    let state = normal.menuBar
    let variants: [(String, MenuBarConfiguration)] = [
        ("stacked-cpu-fan", MenuBarConfiguration(layout: .stacked, items: [.cpu, .fan])),
        ("stacked-all", MenuBarConfiguration(layout: .stacked, items: MenuBarItem.allCases)),
        ("stacked-memory", MenuBarConfiguration(layout: .stacked, items: [.cpu, .memory, .fan, .swap])),
        ("inline-memory", MenuBarConfiguration(layout: .inline, items: [.cpu, .memory])),
        ("stacked-formats", MenuBarConfiguration(layout: .stacked, readings: [MenuBarReading(.memory, .used), MenuBarReading(.cpu, .hottest),
                                                                         MenuBarReading(.swap), MenuBarReading(.fan, .percent)])),
        ("stacked-noicon", MenuBarConfiguration(icon: .none, layout: .stacked, items: [.cpu, .gpu])),
        ("heartbeat-stacked", MenuBarConfiguration(icon: .heartbeat, layout: .stacked, items: [.cpu, .fan])),
        ("fan-inline", MenuBarConfiguration(icon: .fan, layout: .inline, items: [.cpu, .fan])),
        ("pulse-only", MenuBarConfiguration(icon: .pulse, items: [])),
        ("heartbeat-only", MenuBarConfiguration(icon: .heartbeat, items: [])),
        ("inline-cpu-fan", MenuBarConfiguration(layout: .inline, items: [.cpu, .fan])),
        ("stacked-mono", MenuBarConfiguration(monochrome: true, layout: .stacked, items: [.cpu, .fan]))
    ]
    // Memory under pressure: tinted values, and none when monochrome.
    var pressured = state
    pressured.memoryPressure = .warning
    for (name, configuration) in [("memory-warning", MenuBarConfiguration(icon: .heartbeat, layout: .stacked, items: [.cpu, .memory, .fan, .swap])),
                                  ("memory-warning-inline", MenuBarConfiguration(layout: .inline, items: [.cpu, .memory])),
                                  ("memory-warning-mono", MenuBarConfiguration(monochrome: true, layout: .stacked, items: [.cpu, .memory]))] {
        for scheme in [ColorScheme.light, .dark] {
            await render(MenuBarPreview(state: pressured, configuration: configuration, animated: false).frame(width: 220).padding(8),
                         scheme: scheme, to: output.appendingPathComponent("menubar-\(name)-\(scheme == .dark ? "dark" : "light").png"))
        }
    }
    for (name, configuration) in variants {
        for scheme in [ColorScheme.light, .dark] {
            await render(MenuBarPreview(state: state, configuration: configuration, animated: false).frame(width: 220).padding(8),
                         scheme: scheme, to: output.appendingPathComponent("menubar-\(name)-\(scheme == .dark ? "dark" : "light").png"))
        }
    }
    for (name, store, curve) in [("curves", normal, "balanced"), ("curves-user", normal, "night"), ("curves-points", normal, "steady"), ("curves-readonly", readOnly, "silent"), ("curves-preset-modified", edited, "balanced"),
                                ("curves-macbookpro", macBookPro, "night"), ("curves-fanless", fanless, "night")] {
        for scheme in [ColorScheme.light, .dark] {
            await render(SettingsView(store: store, pane: .curves, navigation: SettingsNavigation(selectedCurve: curve)), scheme: scheme,
                         to: output.appendingPathComponent("settings-\(name)-\(scheme == .dark ? "dark" : "light").png"))
        }
    }
    // The guided creation of a curve, step by step.
    let assistant = CurveAssistant(range: FanSpeedRange(minimumRPM: 1000, maximumRPM: 4900))
    assistant.label = "Late night"
    for step in CurveAssistantStep.allCases {
        for scheme in [ColorScheme.light, .dark] {
            await render(CurveAssistantSheet(assistant: assistant, store: normal, hasFanRange: true) { _ in }, scheme: scheme,
                         to: output.appendingPathComponent("curve-assistant-\(step.rawValue + 1)-\(step.title.lowercased())-\(scheme == .dark ? "dark" : "light").png"))
        }
        assistant.next()
    }
    // Stress test sheet: a finished run over the previous one.
    let stress = StressTestModel.preview(profile: "night", title: "Night",
                                         samples: StressTestModel.simulatedSamples(peakCPU: 84, peakRPM: 2900, rampAt: 22),
                                         previous: StressTestModel.simulatedSamples(peakCPU: 88, peakRPM: 2300, rampAt: 34))
    for scheme in [ColorScheme.light, .dark] {
        await render(StressTestSheet(model: stress, fanRange: 1000...4900), scheme: scheme,
                     to: output.appendingPathComponent("stress-test-\(scheme == .dark ? "dark" : "light").png"))
    }
    // Automation pane with example rules.
    let automationDefaults = UserDefaults(suiteName: "pulse.snapshots.automation")!
    automationDefaults.removePersistentDomain(forName: "pulse.snapshots.automation")
    let automation = AutomationController(store: normal, defaults: automationDefaults, observeSystem: false)
    automation.setRules([
        AutomationRule(condition: .appsRunning(["com.apple.Chess"]), profile: "performance"),
        AutomationRule(condition: .lowPowerMode, profile: "silent", enabled: false),
    ])
    for scheme in [ColorScheme.light, .dark] {
        await render(SettingsView(store: normal, pane: .automation, automation: automation), scheme: scheme,
                     to: output.appendingPathComponent("settings-automation-\(scheme == .dark ? "dark" : "light").png"))
    }
    // The exact-position label shown on the selected (or dragged) point.
    var labelled = FanCurvePresets.balanced
    labelled.name = "labelled"
    let labelledModel = CurveEditorModel(spec: labelled, range: FanSpeedRange(minimumRPM: 1000, maximumRPM: 4900))
    labelledModel.setKind(nil)
    labelledModel.selectedPoint = 1
    for scheme in [ColorScheme.light, .dark] {
        await render(CurveEditor(model: labelledModel, unit: .constant(.percent), hasFanRange: true).frame(width: 530).padding(20), scheme: scheme,
                     to: output.appendingPathComponent("editor-label-\(scheme == .dark ? "dark" : "light").png"))
    }
    for scheme in [ColorScheme.light, .dark] {
        await render(SettingsView(store: normal, pane: .general), scheme: scheme, to: output.appendingPathComponent("settings-\(scheme == .dark ? "dark" : "light").png"))
        await render(SettingsView(store: updates, pane: .about), scheme: scheme, to: output.appendingPathComponent("settings-about-\(scheme == .dark ? "dark" : "light").png"))
    }
    // Service pane: with a service that hands the fans back when Pulse
    // quits, and with an older one that cannot.
    let oldService = SampleService()
    oldService.leaseSupported = false
    let oldDaemon = await PulseStore.preview(oldService, samples: 3)
    for (name, store) in [("service", normal), ("service-old", oldDaemon), ("service-not-installed", readOnly),
                          ("service-approval", approval), ("service-not-responding", stale), ("service-classic", classic),
                          ("service-other-copy", otherCopy)] {
        for scheme in [ColorScheme.light, .dark] {
            await render(SettingsView(store: store, pane: .service), scheme: scheme,
                         to: output.appendingPathComponent("settings-\(name)-\(scheme == .dark ? "dark" : "light").png"))
        }
    }
    // What Pulse explains before macOS asks for the approval.
    for explainer in ServiceExplainer.allCases {
        for scheme in [ColorScheme.light, .dark] {
            await render(ServiceExplainerView(explainer: explainer), scheme: scheme,
                         to: output.appendingPathComponent("service-explainer-\(explainer.rawValue)-\(scheme == .dark ? "dark" : "light").png"))
        }
    }
    // Sensors section on a MacBook, with a slower pace on battery.
    let batteryService = SampleService(fanRanges: SampleService.macBookProFans)
    batteryService.samplingInterval = 1
    batteryService.batterySamplingInterval = 4
    batteryService.onBattery = false
    let batteryStore = await PulseStore.preview(batteryService)
    for scheme in [ColorScheme.light, .dark] {
        await render(Form { SamplingSettings(store: batteryStore, hasBattery: true) }.formStyle(.grouped).frame(width: 780, height: 330), scheme: scheme,
                     to: output.appendingPathComponent("settings-sensors-battery-\(scheme == .dark ? "dark" : "light").png"))
    }
    // Heartbeat frames (rest, decay, peak) at several temperatures.
    let strip = VStack(alignment: .leading, spacing: 10) {
        ForEach([MenuBarIcon.pulse, .heartbeat], id: \.self) { icon in
            HStack(spacing: 18) {
                ForEach([50.0, 70.0, 88.0, 100.0], id: \.self) { celsius in
                    HStack(spacing: 6) {
                        ForEach([0.0, 0.45, 1.0], id: \.self) { beat in
                            let drawing = MenuBarDrawing(icon: icon, layout: .stacked, entries: [], heatCelsius: celsius, beat: beat)
                            Image(nsImage: MenuBarRenderer.image(drawing))
                                .renderingMode(drawing.isTemplate ? .template : .original)
                        }
                    }
                    .padding(4)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 5))
                }
            }
        }
    }
    .padding(10)
    for scheme in [ColorScheme.light, .dark] {
        await render(strip, scheme: scheme, to: output.appendingPathComponent("beats-\(scheme == .dark ? "dark" : "light").png"))
    }

    // Preset curves for the README (assets/img/curves-{light,dark}.png).
    for scheme in [ColorScheme.light, .dark] {
        await render(CurvesChart.presets.frame(width: 720, height: 360).padding(24),
                     scheme: scheme, to: output.appendingPathComponent("curves-\(scheme == .dark ? "dark" : "light").png"))
    }
}

await main()
