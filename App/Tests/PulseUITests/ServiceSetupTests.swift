import AppKit
import Foundation
import ServiceManagement
import PulseClient
import PulseProtocol
import Testing
@testable import PulseUI

/// Installing the service with macOS's approval, on a fake `SMAppService`.
@MainActor
struct ServiceSetupTests {
    private let unavailable = DaemonState.unavailable(message: "pulsed is not running.")

    @Test func statusFollowsTheRegistrationWhileNothingAnswers() {
        #expect(ServiceStatus.derive(registration: .notRegistered, daemon: unavailable, kind: nil, enabledFor: nil) == .notInstalled)
        #expect(ServiceStatus.derive(registration: .requiresApproval, daemon: unavailable, kind: nil, enabledFor: nil) == .awaitingApproval)
        #expect(ServiceStatus.derive(registration: .notFound, daemon: unavailable, kind: nil, enabledFor: nil) == .unavailable)
        #expect(ServiceStatus.derive(registration: .enabled, daemon: unavailable, kind: nil, enabledFor: 3) == .starting)
        #expect(ServiceStatus.derive(registration: .enabled, daemon: unavailable, kind: nil, enabledFor: 30) == .notResponding,
                "approved but silent: macOS refuses to run it (stale launcher) or it keeps failing")
        #expect(ServiceStatus.derive(registration: nil, daemon: .connecting, kind: nil, enabledFor: nil) == .checking)
    }

    @Test func aRunningServiceIsRunningWhateverItsKind() {
        let connected = DaemonState.connected(version: "1.3.0")
        #expect(ServiceStatus.derive(registration: .enabled, daemon: connected, kind: .app, enabledFor: nil) == .running(version: "1.3.0", kind: .app))
        #expect(ServiceStatus.derive(registration: .notRegistered, daemon: connected, kind: nil, enabledFor: nil) == .running(version: "1.3.0", kind: .classic),
                "a daemon before 1.3 reports no kind: classic")
        #expect(ServiceStatus.derive(registration: .requiresApproval, daemon: connected, kind: .classic, enabledFor: nil) == .awaitingApproval,
                "the move is half done: say what is left")
    }

    @Test func theRegistrationIsNotAskedWhileTheAppServiceAnswers() {
        let registrar = CountingRegistrar(.enabled)
        let setup = ServiceSetup(registrar: registrar)
        setup.observe(daemon: .connected(version: "1.3.0"), service: DaemonServiceDTO(kind: .app))
        setup.observe(daemon: .connected(version: "1.3.0"), service: DaemonServiceDTO(kind: .app))
        #expect(registrar.statusCalls == 0)
        setup.observe(daemon: unavailable, service: nil)
        #expect(registrar.statusCalls == 1)
        // A classic daemon: an occasional look, for a move approved meanwhile.
        let start = Date()
        setup.observe(daemon: .connected(version: "1.2.0"), service: nil, now: start.addingTimeInterval(2))
        #expect(registrar.statusCalls == 1)
        setup.observe(daemon: .connected(version: "1.2.0"), service: nil, now: start.addingTimeInterval(ServiceSetup.classicCheckInterval + 1))
        #expect(registrar.statusCalls == 2)
    }

    @Test func approvedButSilentBecomesNotRespondingAfterTheGrace() {
        let setup = ServiceSetup.preview(.enabled)
        let start = Date()
        setup.observe(daemon: unavailable, service: nil, now: start)
        #expect(setup.status == .starting)
        setup.observe(daemon: unavailable, service: nil, now: start.addingTimeInterval(ServiceStatus.startGrace + 1))
        #expect(setup.status == .notResponding)
        #expect(setup.suggestedExplainer == .reapprove)
        setup.observe(daemon: .connected(version: "1.3.0"), service: DaemonServiceDTO(kind: .app), now: start.addingTimeInterval(30))
        #expect(setup.status == .running(version: "1.3.0", kind: .app))
    }

    @Test func installingShowsTheExplanationFirstAndCancelDoesNothing() {
        let registrar = FixedRegistrar(.notRegistered)
        let setup = ServiceSetup(registrar: registrar)
        var shown: [ServiceExplainer] = []
        setup.presentExplainer = { shown.append($0) }
        setup.observe(daemon: unavailable, service: nil)
        #expect(setup.suggestedExplainer == .install)
        setup.begin(.install)
        #expect(shown == [.install])
        // Cancel closes the window: nothing reaches macOS.
        #expect(registrar.log.isEmpty)
        #expect(registrar.status() == .notRegistered)
    }

    @Test func aClassicInstallIsOfferedTheMoveOnceByItself() throws {
        let defaults = try #require(UserDefaults(suiteName: "pulse-tests-migration-\(UUID().uuidString)"))
        let classic = DaemonState.connected(version: "1.2.0")
        let setup = ServiceSetup(registrar: FixedRegistrar(.notRegistered), defaults: defaults)
        var shown: [ServiceExplainer] = []
        setup.presentExplainer = { shown.append($0) }
        setup.observe(daemon: classic, service: nil)
        setup.observe(daemon: classic, service: nil, now: Date().addingTimeInterval(60))
        #expect(shown == [.migrate], "once, not at every poll")
        // A later launch remembers it: the popover notice is enough.
        let relaunched = ServiceSetup(registrar: FixedRegistrar(.notRegistered), defaults: defaults)
        relaunched.presentExplainer = { shown.append($0) }
        relaunched.observe(daemon: classic, service: nil)
        #expect(shown == [.migrate])
        #expect(relaunched.suggestedExplainer == .migrate)
    }

    @Test func nothingIsOfferedUnaskedForANewInstallOrWithoutDefaults() throws {
        let defaults = try #require(UserDefaults(suiteName: "pulse-tests-migration-\(UUID().uuidString)"))
        var shown: [ServiceExplainer] = []
        let fresh = ServiceSetup(registrar: FixedRegistrar(.notRegistered), defaults: defaults)
        fresh.presentExplainer = { shown.append($0) }
        fresh.observe(daemon: unavailable, service: nil)
        #expect(fresh.suggestedExplainer == .install)
        let preview = ServiceSetup.preview(.notRegistered)
        preview.presentExplainer = { shown.append($0) }
        preview.observe(daemon: .connected(version: "1.2.0"), service: nil)
        #expect(shown.isEmpty, "a first install waits for a click; previews never open windows")
    }

    @Test func continueRegistersThenOpensLoginItems() async {
        let registrar = FixedRegistrar(.notRegistered)
        let setup = ServiceSetup(registrar: registrar)
        var refreshed = 0
        setup.onChange = { refreshed += 1 }
        await setup.confirm(.install)
        #expect(registrar.log == ["register", "openLoginItems"])
        #expect(setup.registration == .requiresApproval)
        #expect(setup.error == nil)
        #expect(refreshed == 1)
        setup.observe(daemon: unavailable, service: nil)
        #expect(setup.status == .awaitingApproval)
    }

    @Test func approvingAgainForgetsTheOldApprovalFirst() async {
        let registrar = FixedRegistrar(.enabled)
        let setup = ServiceSetup(registrar: registrar)
        await setup.confirm(.reapprove)
        #expect(registrar.log == ["unregister", "register", "openLoginItems"])
    }

    /// Seen on a Mac mini: the app service approved but never started (launchd:
    /// "The specified path is not a bundle"), the classic one still running.
    /// Continue registered an already registered service, and nothing happened.
    @Test func continuingAMoveWhoseServiceNeverStartedRegistersItAfresh() async {
        let registrar = FixedRegistrar(.enabled)
        let setup = ServiceSetup(registrar: registrar)
        setup.observe(daemon: .connected(version: "1.2.0"), service: nil)
        #expect(setup.suggestedExplainer == .migrate)
        await setup.confirm(.migrate)
        #expect(registrar.log.prefix(2) == ["unregister", "register"])
    }

    /// Seen after moving Pulse.app: Approve Again forgot the service, then
    /// macOS refused the registration 6 ms later; a click on Install… later
    /// worked. Pulse now tries again by itself.
    @Test func approvingAgainRetriesWhileMacOSStillForgetsTheService() async {
        let registrar = RefusingRegistrar(refusals: 2)
        let setup = ServiceSetup(registrar: registrar)
        await setup.confirm(.reapprove)
        #expect(setup.error == nil)
        #expect(registrar.log == ["unregister", "register", "register", "register"])
    }

    @Test func aFirstInstallThatMacOSRefusesIsReportedAtOnce() async {
        let registrar = RefusingRegistrar(refusals: 1, state: .notRegistered)
        let setup = ServiceSetup(registrar: registrar)
        await setup.confirm(.install)
        #expect(setup.error != nil)
        #expect(registrar.log == ["register"], "nothing was forgotten: no reason to wait")
    }

    /// Seen after moving Pulse.app: launchd gave up after 2 s, Pulse said
    /// "Starting" for 20 more before offering Approve Again.
    @Test func aServiceLaunchdCannotLaunchIsNotRespondingAtOnce() {
        let registrar = FixedRegistrar(.enabled)
        let setup = ServiceSetup(registrar: registrar)
        let start = Date()
        setup.observe(daemon: unavailable, service: nil, now: start)
        #expect(setup.status == .starting)
        registrar.setLaunchFails(true)
        setup.observe(daemon: unavailable, service: nil, now: start.addingTimeInterval(3))
        #expect(setup.status == .notResponding)
        #expect(setup.suggestedExplainer == .reapprove)
    }

    @Test func launchdsSpawnFailureIsReadFromItsOwnWords() {
        let failed = "system/com.stormacq.pulse.service = {\n\tstate = spawn scheduled\n\tlast exit code = 78: EX_CONFIG\n\tjob state = spawn failed\n}"
        let refusedByTheLauncher = "system/com.stormacq.pulse.service = {\n\tstate = spawn scheduled\n\tlast exit code = 78: EX_CONFIG\n}"
        let running = "system/com.stormacq.pulse.service = {\n\tstate = running\n\tjob state = running\n}"
        #expect(AppServiceRegistrar.spawnFailed(in: failed))
        #expect(!AppServiceRegistrar.spawnFailed(in: refusedByTheLauncher), "a refused pulsed is not fixed by approving again")
        #expect(!AppServiceRegistrar.spawnFailed(in: running))
        #expect(!AppServiceRegistrar.spawnFailed(in: ""))
    }

    @Test func movingAClassicInstallRegistersTheAppService() async {
        let registrar = FixedRegistrar(.notRegistered)
        let setup = ServiceSetup(registrar: registrar)
        setup.observe(daemon: .connected(version: "1.2.0"), service: nil)
        #expect(setup.status == .running(version: "1.2.0", kind: .classic))
        #expect(setup.suggestedExplainer == .migrate)
        await setup.confirm(.migrate)
        #expect(registrar.log == ["register", "openLoginItems"])
        setup.observe(daemon: .connected(version: "1.2.0"), service: nil)
        #expect(setup.status == .awaitingApproval)
    }

    @Test func aBuildWithoutTheServiceOffersNothing() async {
        let setup = ServiceSetup.preview(.notFound)
        setup.observe(daemon: unavailable, service: nil)
        #expect(setup.status == .unavailable)
        #expect(setup.suggestedExplainer == nil)
        setup.observe(daemon: .connected(version: "1.2.0"), service: nil)
        #expect(setup.suggestedExplainer == nil, "no move offered either")
        await setup.confirm(.install)
        #expect(setup.error != nil)
    }

    @Test func uninstallUnregistersWithoutAPassword() async {
        let registrar = FixedRegistrar(.enabled)
        let setup = ServiceSetup(registrar: registrar)
        await setup.uninstall()
        #expect(registrar.log == ["unregister"])
        #expect(setup.registration == .notRegistered)
    }

    /// Seen with a development build next to the installed Pulse: Uninstall…
    /// only said "Operation not permitted".
    @Test func aServiceFromAnotherCopyIsLeftToThatCopy() async {
        let registrar = FixedRegistrar(.notRegistered)
        let here = ServiceSetup.AppHome(path: "/Users/me/dev/dist/Pulse.app", exists: { _ in true })
        let setup = ServiceSetup(registrar: registrar, home: here)
        setup.observe(daemon: .connected(version: "2.0.0"), service: DaemonServiceDTO(kind: .app, appBundlePath: "/Applications/Pulse.app"))
        #expect(setup.otherCopyPath == "/Applications/Pulse.app")
        #expect(setup.status == .running(version: "2.0.0", kind: .app))

        await setup.uninstall()
        #expect(registrar.log.isEmpty, "macOS would refuse")
        #expect(setup.error?.contains("/Applications/Pulse.app") == true)
    }

    @Test func aRefusalSaysWhatToDo() async {
        struct Refusal: LocalizedError, CustomNSError {
            static let errorDomain = "SMAppServiceErrorDomain"
            var errorCode: Int
            var errorDescription: String? { "Operation not permitted" }
        }
        let refused = ServiceRefusal.describe(Refusal(errorCode: 1))
        #expect(refused.contains("restart the Mac") && refused.contains("Operation not permitted"))
        #expect(ServiceRefusal.describe(Refusal(errorCode: 22)) == "Operation not permitted", "other errors speak for themselves")
    }

    @Test func thisCopysServiceIsNotAnotherCopys() {
        let here = ServiceSetup.AppHome(path: "/Applications/Pulse.app", exists: { _ in true })
        let setup = ServiceSetup(registrar: FixedRegistrar(.enabled), home: here)
        setup.observe(daemon: .connected(version: "2.0.0"), service: DaemonServiceDTO(kind: .app, appBundlePath: "/Applications/Pulse.app"))
        #expect(setup.otherCopyPath == nil)
        setup.observe(daemon: .connected(version: "1.3.0"), service: DaemonServiceDTO(kind: .app))
        #expect(setup.otherCopyPath == nil, "an older service does not say where it comes from")
    }

    @Test func restartAndTheCommandGoThroughTheService() async {
        let service = SampleService()
        let setup = ServiceSetup.preview(.enabled, service: service)
        #expect(await setup.installCommandLineTool())
        service.restartFails = true
        await setup.restart()
        #expect(setup.error?.contains("did not restart") == true)
    }

    @Test func uninstallingCompletelyGoesThroughTheServiceThenMacOS() async {
        let service = SampleService()
        let registrar = FixedRegistrar(.enabled)
        let setup = ServiceSetup(registrar: registrar, service: service)
        setup.observe(daemon: .connected(version: "1.3.0"), service: DaemonServiceDTO(kind: .app))
        let leftovers = await setup.removeEverythingButTheApp()
        #expect(leftovers.isEmpty)
        #expect(service.removals == 1, "root removes the config, the link and its files")
        #expect(registrar.log.contains("unregister"), "then macOS forgets the service, without a password")
        #expect(registrar.status() == .notRegistered)
    }

    @Test func uninstallingWithoutAnAnsweringServiceListsTheCommandsLeft() async {
        let registrar = FixedRegistrar(.notRegistered)
        let setup = ServiceSetup(registrar: registrar, service: SampleService(failing: true))
        setup.observe(daemon: unavailable, service: nil)
        let leftovers = await setup.removeEverythingButTheApp()
        #expect(leftovers.contains { $0.contains("rm -rf /etc/pulse") })
        #expect(!registrar.log.contains("unregister"), "nothing registered: nothing to ask macOS")
        #expect(ServiceSetup.manualRemovalCommands(classicInstalled: true).first == "sudo launchctl bootout system/com.stormacq.pulse.daemon")
        #expect(!ServiceSetup.manualRemovalCommands(classicInstalled: false).contains { $0.contains("launchctl") })
    }

    @Test func theStoreFeedsTheSetup() async {
        let registrar = FixedRegistrar(.requiresApproval)
        let store = PulseStore(service: SampleService(failing: true), fallback: nil, serviceSetup: ServiceSetup(registrar: registrar))
        await store.refresh()
        #expect(store.serviceSetup.status == .awaitingApproval)
    }
}

/// Counts status queries (each one is a call into macOS).
private final class CountingRegistrar: ServiceRegistrar, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private let state: ServiceRegistration
    init(_ state: ServiceRegistration) { self.state = state }
    var statusCalls: Int { lock.withLock { calls } }
    func status() -> ServiceRegistration { lock.withLock { calls += 1; return state } }
    func register() throws {}
    func unregister() async throws {}
    func openLoginItems() {}
}

/// The service is installed, updated and removed with `SMAppService`: no
/// administrator script (`osascript … with administrator privileges`) is left
/// in the app, whose dialog says Apple could not check it for malware.
struct NoAdministratorScriptTests {
    @Test func theAppRunsNoAdministratorScript() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" }
        #expect(files.count > 20)
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for forbidden in ["osascript", "with administrator privileges", "AuthorizationExecuteWithPrivileges", "NSAppleScript"] {
                #expect(!text.contains(forbidden), "\(file.lastPathComponent) contains \(forbidden)")
            }
        }
    }

    @Test func theAppNoLongerAsksForAppleEvents() throws {
        let plist = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/Info.plist")
        #expect(!(try String(contentsOf: plist, encoding: .utf8)).contains("NSAppleEventsUsageDescription"))
    }
}

/// macOS reports `.notFound` for a daemon it has never registered, plist or not.
struct RegistrationStatusTests {
    @Test func aNeverRegisteredServiceInABundleWithItsPlistCanBeInstalled() {
        #expect(AppServiceRegistrar.registration(.notFound, plistInBundle: true) == .notRegistered)
        #expect(AppServiceRegistrar.registration(.notFound, plistInBundle: false) == .notFound)
        #expect(AppServiceRegistrar.registration(.enabled, plistInBundle: true) == .enabled)
        #expect(AppServiceRegistrar.registration(.requiresApproval, plistInBundle: true) == .requiresApproval)
        #expect(AppServiceRegistrar.registration(.notRegistered, plistInBundle: false) == .notRegistered)
    }
}

/// `terminate` called from a task hangs: Pulse answers `.terminateLater` and
/// replies from another main-actor task (seen after "Uninstall Pulse Completely").
struct QuitFromATaskTests {
    @Test func nothingTerminatesFromInsideATask() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var offenders: [String] = []
        for case let file as URL in files where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            if text.range(of: #"Task\s*\{[^}]*\.terminate\("#, options: .regularExpression) != nil {
                offenders.append(file.lastPathComponent)
            }
        }
        #expect(offenders.isEmpty, "terminate from a task: \(offenders)")
    }
}

/// The explanation opens as a sheet on the Settings window, like the stress
/// test on the Curves pane, and in a window of its own when it cannot.
@MainActor
struct ExplainerPresentationTests {
    private func hostWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }

    @Test func itIsASheetOnTheSettingsWindow() {
        let host = hostWindow()
        let controller = ServiceExplainerWindowController(setup: .preview(.notRegistered)) { host }
        controller.show(.install)
        #expect(host.attachedSheet != nil)
        controller.show(.migrate)
        #expect(host.sheets.count == 1, "showing it again reuses the sheet")
        if let sheet = host.attachedSheet { host.endSheet(sheet) }
    }

    @Test func itHasItsOwnWindowWithoutAHost() {
        let controller = ServiceExplainerWindowController(setup: .preview(.notRegistered)) { nil }
        let before = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
        controller.show(.install)
        let opened = NSApplication.shared.windows.filter { !before.contains(ObjectIdentifier($0)) && $0.isVisible }
        #expect(opened.count == 1)
        opened.forEach { $0.close() }
    }
}

/// Refuses the first registrations, like macOS right after `unregister`.
final class RefusingRegistrar: ServiceRegistrar, @unchecked Sendable {
    private let lock = NSLock()
    private var refusals: Int
    private var state: ServiceRegistration
    private var calls: [String] = []

    init(refusals: Int, state: ServiceRegistration = .enabled) {
        self.refusals = refusals
        self.state = state
    }

    var log: [String] { lock.withLock { calls } }
    func status() -> ServiceRegistration { lock.withLock { state } }

    func register() throws {
        try lock.withLock {
            calls.append("register")
            if refusals > 0 {
                refusals -= 1
                throw InstallerError("Job is not allowed to bootstrap.")
            }
            state = .enabled
        }
    }

    func unregister() async throws {
        lock.withLock {
            calls.append("unregister")
            state = .notRegistered
        }
    }

    func openLoginItems() { lock.withLock { calls.append("openLoginItems") } }
}

/// macOS's bash (3.2) reads a non-ASCII character right after `$name` as part
/// of the name: `"$TARGET…"` stopped install-check.sh with "unbound variable".
struct ScriptVariableTests {
    @Test func noVariableIsFollowedByANonASCIICharacter() throws {
        let scripts = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("scripts")
        let files = try #require(FileManager.default.enumerator(at: scripts, includingPropertiesForKeys: nil))
        var offenders: [String] = []
        var checked = 0
        for case let file as URL in files where file.pathExtension == "sh" {
            checked += 1
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
            for (number, line) in lines.enumerated()
            where line.range(of: #"\$[A-Za-z_][A-Za-z0-9_]*[^\x00-\x7F]"#, options: .regularExpression) != nil {
                offenders.append("\(file.lastPathComponent):\(number + 1)")
            }
        }
        #expect(checked > 5, "the scripts were found")
        #expect(offenders.isEmpty, "write ${name} before a non-ASCII character: \(offenders)")
    }
}

/// Pulse.app moved since its service was approved: macOS still points the
/// service at the old copy. Pulse re-registers from its new place, by itself.
@MainActor
struct FollowingAMoveTests {
    private let running = DaemonState.connected(version: "1.3.0")

    private func setup(_ registrar: FixedRegistrar, oldCopyExists: Bool) -> ServiceSetup {
        ServiceSetup(registrar: registrar, home: .init(path: "/Applications/Pulse.app", exists: { _ in oldCopyExists }))
    }

    private func settle(_ registrar: FixedRegistrar, calls: Int) async {
        for _ in 0..<100 where registrar.log.count < calls { try? await Task.sleep(for: .milliseconds(10)) }
    }

    @Test func aServiceRegisteredFromAVanishedCopyIsRegisteredFromHere() async {
        let registrar = FixedRegistrar(.enabled)
        let setup = setup(registrar, oldCopyExists: false)
        let moved = DaemonServiceDTO(kind: .app, appBundlePath: "/Users/someone/Applications/Pulse.app")
        setup.observe(daemon: running, service: moved)
        await settle(registrar, calls: 2)
        #expect(registrar.log == ["unregister", "register"])
        // Once per launch, whatever the next polls say.
        setup.observe(daemon: running, service: moved, now: Date().addingTimeInterval(5))
        try? await Task.sleep(for: .milliseconds(100))
        #expect(registrar.log == ["unregister", "register"])
    }

    @Test func anotherCopyThatStillExistsKeepsItsService() async {
        let registrar = FixedRegistrar(.enabled)
        let setup = setup(registrar, oldCopyExists: true)
        setup.observe(daemon: running, service: DaemonServiceDTO(kind: .app, appBundlePath: "/Users/someone/dist/Pulse.app"))
        try? await Task.sleep(for: .milliseconds(100))
        #expect(registrar.log.isEmpty)
    }

    @Test func aServiceRegisteredFromHereIsLeftAlone() async {
        let registrar = FixedRegistrar(.enabled)
        let setup = setup(registrar, oldCopyExists: false)
        setup.observe(daemon: running, service: DaemonServiceDTO(kind: .app, appBundlePath: "/Applications/Pulse.app/"))
        setup.observe(daemon: .connected(version: "1.2.0"), service: nil)
        try? await Task.sleep(for: .milliseconds(100))
        #expect(registrar.log.isEmpty, "the same place, or a classic service: nothing to follow")
    }
}
