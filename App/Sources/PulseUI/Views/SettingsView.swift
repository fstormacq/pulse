import AppKit
import ProductIdentity
import PulseProtocol
import SwiftUI

/// Settings panes, hosted by `SettingsWindowController` in a toolbar-style tab
/// view, like the Settings windows of Apple's apps.
public enum SettingsPane: String, CaseIterable, Sendable {
    case general, curves, automation, service, about

    public var title: String {
        switch self {
        case .general: return "General"
        case .curves: return "Curves"
        case .automation: return "Automation"
        case .service: return "Service"
        case .about: return "About"
        }
    }

    public var systemImage: String {
        switch self {
        case .general: return "gearshape"
        case .curves: return "chart.xyaxis.line"
        case .automation: return "wand.and.stars"
        case .service: return "lock.shield"
        case .about: return "info.circle"
        }
    }

    /// One fixed size for every pane, so switching tabs doesn't resize the
    /// window (it jumped between very different sizes). Fixed because a
    /// grouped Form has no reliable intrinsic height, and an unsized pane was
    /// laid out empty until the user switched tabs.
    public var size: CGSize { CGSize(width: 780, height: 760) }
}

public struct SettingsView: View {
    let store: PulseStore
    let pane: SettingsPane
    let navigation: SettingsNavigation
    let automation: AutomationController?

    public init(store: PulseStore, pane: SettingsPane, navigation: SettingsNavigation = SettingsNavigation(), automation: AutomationController? = nil) {
        self.store = store
        self.pane = pane
        self.navigation = navigation
        self.automation = automation
    }

    public var body: some View {
        Group {
            switch pane {
            case .general: GeneralSettings(store: store)
            case .curves: CurvesSettings(store: store, navigation: navigation)
            case .automation:
                if let automation {
                    AutomationSettings(store: store, automation: automation)
                } else {
                    ContentUnavailableView("Automation Unavailable", systemImage: "wand.and.stars")
                }
            case .service: ServiceSettings(store: store)
            case .about: AboutView(updates: store.updates)
            }
        }
        .frame(width: pane.size.width, height: pane.size.height)
    }
}

struct GeneralSettings: View {
    let store: PulseStore
    @AppStorage(SettingsKey.menuBarIcon) private var icon: MenuBarIcon = .pulse
    @AppStorage(SettingsKey.menuBarHeartbeat) private var heartbeat: HeartbeatMode = .whenWarm
    @AppStorage(SettingsKey.menuBarMonochrome) private var monochrome = false
    @AppStorage(SettingsKey.menuBarLayout) private var layout: MenuBarLayout = .stacked
    @AppStorage(SettingsKey.menuBarReadings) private var readingsText = MenuBarConfiguration.encodeReadings(MenuBarConfiguration().readings)
    @AppStorage(SettingsKey.safetyNotifications) private var safetyNotifications = true
    @State private var launchAtLogin = ServiceInstaller.launchesAtLogin
    @State private var loginError: String?

    private var readings: Binding<[MenuBarReading]> {
        Binding {
            MenuBarConfiguration.decodeReadings(readingsText)
        } set: {
            readingsText = MenuBarConfiguration.encodeReadings($0)
        }
    }

    private var configuration: MenuBarConfiguration {
        MenuBarConfiguration(icon: icon, heartbeat: heartbeat, monochrome: monochrome, layout: layout,
                             readings: readings.wrappedValue)
    }

    /// Readings this Mac can show: no fan on a fanless MacBook Air.
    private var offeredItems: [MenuBarItem] {
        let fanless = store.telemetry != nil && store.fans.isEmpty
        return MenuBarItem.allCases.filter { !(fanless && $0 == .fan) }
    }

    private var heartbeatHelp: String {
        var text = icon == .pulse && !monochrome ? "The dot turns from green to yellow, orange and red as the CPU warms up. " : ""
        switch heartbeat {
        case .off: text += "The icon stays still."
        case .whenWarm: text += "It starts beating above \(Int(HeartbeatMode.warmThresholdCelsius)) °C, faster as the Mac heats up (40 to 120 beats per minute). Still at rest, so it costs nothing."
        case .always: text += "It beats all the time, faster as the Mac heats up (40 to 120 beats per minute). Each beat redraws the menu bar, which costs about 2–3% CPU."
        }
        return text
    }

    var body: some View {
        Form {
            // What the menu bar shows, top to bottom: the preview, the readings
            // (each with its own format, in the user's order), then the icon.
            Section("Menu bar") {
                MenuBarPreview(state: store.menuBar, configuration: configuration)
                ReadingsEditor(readings: readings, offered: offeredItems)
                if !readings.wrappedValue.isEmpty {
                    Picker("Layout", selection: $layout) {
                        ForEach(MenuBarLayout.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                }
                Picker("Icon", selection: $icon) {
                    ForEach(MenuBarIcon.allCases) { Text($0.title).tag($0) }
                }
                Toggle(isOn: $monochrome) {
                    Text("Monochrome")
                    Text("No colour in the menu bar: neither the pulse dot nor a memory reading when macOS runs short of memory.")
                }
                if icon.canAnimate {
                    Picker(selection: $heartbeat) {
                        ForEach(HeartbeatMode.allCases) { Text($0.title).tag($0) }
                    } label: {
                        HStack(spacing: 4) {
                            Text("Heartbeat")
                            InfoButton("Heartbeat", heartbeatHelp)
                        }
                    }
                }
            }
            Section {
                Toggle("Open Pulse at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, enabled in
                        do {
                            try ServiceInstaller.setLaunchesAtLogin(enabled)
                            loginError = nil
                        } catch {
                            loginError = ServiceRefusal.describe(error)
                            launchAtLogin = ServiceInstaller.launchesAtLogin
                        }
                    }
                if let loginError {
                    Text(loginError).font(.caption).foregroundStyle(.red)
                }
                Toggle(isOn: $safetyNotifications) {
                    Text("Notify when the temperature limit is reached")
                    Text("Pulse then hands the fans back to macOS, and tells you again once it cools down.")
                }
            }
            SamplingSettings(store: store)
        }
        .formStyle(.grouped)
    }
}

/// The menu bar item as it will look, beating like the real one, on a menu
/// bar-like strip.
public struct MenuBarPreview: View {
    let state: MenuBarState
    let configuration: MenuBarConfiguration
    let animated: Bool

    public init(state: MenuBarState, configuration: MenuBarConfiguration, animated: Bool = true) {
        self.state = state
        self.configuration = configuration
        self.animated = animated
    }

    public var body: some View {
        let entries = state.entries(configuration)
        let base = MenuBarDrawing(
            icon: configuration.effectiveIcon(hasReadings: !entries.isEmpty),
            layout: configuration.layout,
            entries: entries,
            heatCelsius: state.heatCelsius,
            latched: state.latched,
            fanSymbol: state.symbol,
            monochrome: configuration.monochrome
        )
        // The preview beats whenever the mode is not off, so the effect is visible.
        let beats = animated && configuration.heartbeat != .off && base.icon.canAnimate
        // Two frames per beat, drawn once: the timeline only fires when the
        // frame changes (a 12 fps timeline measured ~11% CPU).
        let rest = MenuBarRenderer.image(base)
        let peak = beats ? MenuBarRenderer.image(Self.frame(base, beat: 1)) : rest
        HStack {
            Spacer()
            TimelineView(BeatSchedule(period: Self.period(base), paused: !beats)) { context in
                Image(nsImage: beats && Self.isPeak(at: context.date, period: Self.period(base)) ? peak : rest)
                    .renderingMode(base.isTemplate ? .template : .original)
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            Spacer()
        }
        .accessibilityLabel("Menu bar preview")
    }

    /// Length of the peak frame, as in `StatusItemController.beatFrames`.
    static let peakDuration: TimeInterval = 0.16

    static func period(_ base: MenuBarDrawing) -> TimeInterval {
        60 / MenuBarState.beatsPerMinute(celsius: base.heatCelsius)
    }

    static func frame(_ base: MenuBarDrawing, beat: Double) -> MenuBarDrawing {
        var frame = base
        frame.beat = beat
        return frame
    }

    /// Whether `date` falls in the peak frame of a beat.
    static func isPeak(at date: Date, period: TimeInterval) -> Bool {
        date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: period) < peakDuration - 0.001
    }

    /// Fires at the start and end of each beat's peak, nothing in between.
    struct BeatSchedule: TimelineSchedule {
        let period: TimeInterval
        let paused: Bool

        func entries(from startDate: Date, mode: TimelineScheduleMode) -> AnyIterator<Date> {
            guard !paused, period > MenuBarPreview.peakDuration else {
                var once = Optional(startDate)
                return AnyIterator { defer { once = nil }; return once }
            }
            let start = startDate.timeIntervalSinceReferenceDate
            var beat = (start / period).rounded(.down)
            var peakEnded = start - beat * period >= MenuBarPreview.peakDuration
            var first = Optional(startDate)
            return AnyIterator {
                if let date = first { first = nil; return date }
                if peakEnded {
                    beat += 1
                    peakEnded = false
                    return Date(timeIntervalSinceReferenceDate: beat * period)
                }
                peakEnded = true
                return Date(timeIntervalSinceReferenceDate: beat * period + MenuBarPreview.peakDuration)
            }
        }
    }
}

struct ServiceSettings: View {
    let store: PulseStore
    @State private var cliLink = ServiceInstaller.installedCLILink
    @State private var confirmingUninstall = false
    @State private var confirmingRemoval = false
    /// Terminal commands for what the service could not remove (nil: none to show).
    @State private var leftovers: [String]?
    @AppStorage(SettingsKey.keepCurvesRunning) private var keepCurvesRunning = false

    private var setup: ServiceSetup { store.serviceSetup }

    /// What happens to the fans when Pulse quits, as it is right now.
    private var keepRunningHelp: String {
        if !store.daemonState.isConnected { return "Available once the service is running." }
        if !store.fanLeaseSupported {
            return "This version of the service always keeps them running. Move it into Pulse to give the fans back to macOS when Pulse quits."
        }
        return keepCurvesRunning
            ? "The service keeps applying your curve after you quit Pulse, until you choose Auto."
            : "When you quit Pulse, macOS takes the fans back. Your curve resumes when you open Pulse."
    }

    /// One sentence under the status: where the service comes from, or what to do.
    private var statusHelp: String {
        switch setup.status {
        case .running(_, .app) where setup.otherCopyPath != nil:
            "This service was installed by another copy of Pulse, in \(setup.otherCopyPath ?? ""). Open that copy to restart or uninstall it."
        case .running(_, .app):
            "A small service inside Pulse sets the fan speeds. macOS runs it, approved in System Settings › Login Items."
        case .running(_, .classic):
            "Installed by an administrator script (Pulse 1.2 and earlier, or \(ProductIdentity.cliName) service install). Move it into Pulse: one approval, and updates won't ask again."
        case .notInstalled:
            "A small service inside Pulse sets the fan speeds. Installing it takes one approval in System Settings."
        case .awaitingApproval:
            "In System Settings › Login Items, turn on Pulse, then confirm with Touch ID or your password."
        case .starting:
            "macOS is starting the service."
        case .notResponding:
            "macOS no longer runs the service; the fans are in its hands. Approving it again restarts it."
        case .unavailable:
            "This copy of Pulse can't install its service. Install Pulse from its GitHub releases or with Homebrew."
        case .checking:
            ""
        }
    }

    var body: some View {
        Form {
            Section("Fan control service") {
                LabeledContent("Status") { statusLabel }
                if !statusHelp.isEmpty {
                    Text(statusHelp)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                // An older service always keeps curves running: show it as on.
                Toggle(isOn: store.daemonState.isConnected && !store.fanLeaseSupported ? .constant(true) : $keepCurvesRunning) {
                    Text("Keep curves running when Pulse is closed")
                    Text(keepRunningHelp)
                }
                .disabled(!store.fanLeaseSupported)
                .onChange(of: keepCurvesRunning) {
                    Task { await store.fanLeaseSettingChanged() }
                }
                if hasActions {
                    HStack {
                        actions
                        if setup.working { ProgressView().controlSize(.small) }
                    }
                    .disabled(setup.working)
                }
            }
            Section("Command line") {
                LabeledContent("\(ProductIdentity.cliName) command") {
                    if let cliLink {
                        Label(cliLink, systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    } else {
                        Button("Install in \(ServiceInstaller.cliLinkPath)") {
                            Task {
                                await setup.installCommandLineTool()
                                cliLink = ServiceInstaller.installedCLILink
                            }
                        }
                        .disabled(setup.working || !isRunningAppService)
                    }
                }
                Text(cliLink == nil && !isRunningAppService
                     ? "Available once the service runs. Then check temperatures and switch profiles from Terminal or over SSH: \(ProductIdentity.cliName) status, \(ProductIdentity.cliName) profile balanced."
                     : "Check temperatures and switch profiles from Terminal or over SSH: \(ProductIdentity.cliName) status, \(ProductIdentity.cliName) profile balanced.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if !store.conflicts.isEmpty {
                Section("Other fan controllers") {
                    ForEach(store.conflicts, id: \.product) { conflict in
                        LabeledContent(conflict.product) {
                            Text(conflict.running ? "Running" : "Installed").foregroundStyle(conflict.running ? .orange : .secondary)
                        }
                    }
                }
            }
            Section {
                LabeledContent {
                    Button("Uninstall Pulse Completely…", role: .destructive) { confirmingRemoval = true }
                        .disabled(setup.working || setup.otherCopyPath != nil)
                } label: {
                    Text("Remove Pulse")
                    Text(setup.otherCopyPath == nil
                         ? "The service, your curves and settings, the \(ProductIdentity.cliName) command, and the app."
                         : "Available in the copy of Pulse that installed the service.")
                }
            }
            if let error = setup.error {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
        .formStyle(.grouped)
        .alert("Uninstall Pulse completely?", isPresented: $confirmingRemoval) {
            Button("Uninstall", role: .destructive) {
                Task {
                    let left = await setup.removeEverythingButTheApp()
                    if left.isEmpty { AppRemoval.removeAppAndQuit() } else { leftovers = left }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(removalMessage)
        }
        .alert("Almost done", isPresented: Binding(get: { leftovers != nil }, set: { if !$0 { leftovers = nil } })) {
            Button("Copy Commands and Finish") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString((leftovers ?? []).joined(separator: "\n"), forType: .string)
                AppRemoval.removeAppAndQuit()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The fan service could not remove everything by itself. Run these commands in Terminal to finish:\n\n" + (leftovers ?? []).joined(separator: "\n"))
        }
        .confirmationDialog("Uninstall the fan control service?", isPresented: $confirmingUninstall) {
            Button("Uninstall", role: .destructive) {
                Task { await setup.uninstall() }
            }
        } message: {
            Text("macOS takes the fans back. Your curves and settings are kept, and you can install the service again at any time.")
        }
    }

    /// What "Uninstall Pulse completely" removes, said before it happens.
    private var removalMessage: String {
        var text = """
        macOS takes the fans back, then Pulse removes:
        • the fan control service
        • your curves and settings (/etc/pulse)
        • the \(ProductIdentity.cliName) command in \(ProductIdentity.cliLinkPath)
        • its preferences and Open at Login
        • the app, moved to the Trash
        """
        if store.updates.channel == .cask {
            text += "\n\nThen run brew uninstall --cask \(ProductIdentity.homebrewCaskFullName) so Homebrew forgets it."
        }
        return text
    }

    private var isRunningAppService: Bool {
        if case .running(_, .app) = setup.status { return true }
        return false
    }

    @ViewBuilder
    private var statusLabel: some View {
        switch setup.status {
        case .running(let version, let kind):
            Label("Running (\(ProductIdentity.daemonName) \(version)\(kind == .classic ? ", older install" : ""))", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .notInstalled:
            Label("Not installed", systemImage: "xmark.circle.fill").foregroundStyle(.secondary)
        case .awaitingApproval:
            Label("Waiting for your approval", systemImage: "hand.raised.fill").foregroundStyle(.orange)
        case .starting:
            Label("Starting…", systemImage: "hourglass").foregroundStyle(.secondary)
        case .notResponding:
            Label("Not responding", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        case .unavailable:
            Label("Not available in this copy", systemImage: "xmark.circle.fill").foregroundStyle(.secondary)
        case .checking:
            Text("Checking…").foregroundStyle(.secondary)
        }
    }

    private var hasActions: Bool {
        switch setup.status {
        case .checking, .starting, .unavailable: false
        default: true
        }
    }

    @ViewBuilder
    private var actions: some View {
        switch setup.status {
        case .notInstalled:
            Button("Install…") { setup.begin(.install) }
        case .awaitingApproval:
            Button("Open System Settings") { setup.openLoginItems() }
            Button("Uninstall") { Task { await setup.uninstall() } }
        case .notResponding:
            Button("Approve Again…") { setup.begin(.reapprove) }
            Button("Uninstall…", role: .destructive) { confirmingUninstall = true }
        case .running(_, .app) where setup.otherCopyPath != nil:
            Button("Show Other Copy") {
                if let path = setup.otherCopyPath { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
            }
        case .running(_, .app):
            Button("Restart") { Task { await setup.restart() } }
            Button("Uninstall…", role: .destructive) { confirmingUninstall = true }
        case .running(_, .classic):
            if setup.suggestedExplainer == .migrate {
                Button("Move into Pulse…") { setup.begin(.migrate) }
            }
        case .checking, .starting, .unavailable:
            EmptyView()
        }
    }
}

struct AboutView: View {
    let updates: UpdateCenter

    var body: some View {
        VStack(spacing: 10) {
            Image(nsImage: NSApplication.shared.applicationIconImage)
                .resizable()
                .frame(width: 96, height: 96)
            Text("Pulse").font(.title2.weight(.semibold))
            Text("Version \(updates.appVersion)")
                .foregroundStyle(.secondary)
            if let version = updates.newerVersion, let url = URL(string: ProductIdentity.releasesURL) {
                Link("Pulse \(version) is available", destination: url)
                    .font(.callout)
            }
            Text("Temperatures and fan control for Apple silicon Macs.")
                .font(.callout)
            HStack(spacing: 4) {
                Text("Built on")
                Link("smctl", destination: URL(string: "https://github.com/leaperone/smctl")!)
                Text("· MIT License")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            Link("github.com/fstormacq/pulse", destination: URL(string: "https://github.com/fstormacq/pulse")!)
                .font(.caption)
        }
        .frame(maxWidth: .infinity)
        .padding()
    }
}
