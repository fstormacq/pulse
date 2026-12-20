import Foundation
import PulseClient
import PulseProtocol
import Testing
@testable import PulseUI

/// Records the restarts asked of the service and answers with `result`.
private final class FakeRestarter: @unchecked Sendable {
    private let lock = NSLock()
    private var _count = 0
    var result: Result<Void, Error> = .success(())
    var count: Int { lock.withLock { _count } }

    func restart() throws {
        lock.withLock { _count += 1 }
        try result.get()
    }
}

@MainActor
struct UpdateCenterTests {
    private let bundle = "/Applications/Pulse.app"
    private var ownService: DaemonServiceDTO { DaemonServiceDTO(kind: .app, appBundlePath: bundle) }

    private func center(app: String = "1.1.0", restarter: FakeRestarter = FakeRestarter(), latest: String? = nil,
                        defaults: UserDefaults = UserDefaults(suiteName: "UpdateCenterTests-\(UUID())")!) -> UpdateCenter {
        UpdateCenter(appVersion: app, bundlePath: bundle, channel: .cask, defaults: defaults,
                     restarter: { try restarter.restart() }, fetchLatest: { latest })
    }

    /// The restart runs in a detached task: wait until it was asked.
    private func settle(_ restarter: FakeRestarter, count: Int = 1) async {
        for _ in 0..<200 where restarter.count < count { try? await Task.sleep(for: .milliseconds(5)) }
        try? await Task.sleep(for: .milliseconds(20))
    }

    @Test func theAppsOwnServiceRestartsOnceWithoutAPassword() async {
        let restarter = FakeRestarter()
        let updates = center(restarter: restarter)
        var refreshed = 0
        updates.onServiceUpdated = { refreshed += 1 }
        let start = Date()
        updates.observe(daemonVersion: "1.0.0", service: ownService, latestFromDaemon: nil, now: start)
        #expect(updates.service == .updating(installed: "1.0.0", available: "1.1.0"))
        await settle(restarter)
        #expect(restarter.count == 1)
        #expect(refreshed == 1)
        // The old version may answer once more before it exits: still updating.
        updates.observe(daemonVersion: "1.0.0", service: ownService, latestFromDaemon: nil, now: start.addingTimeInterval(1))
        #expect(updates.service == .updating(installed: "1.0.0", available: "1.1.0"))
        updates.observe(daemonVersion: "1.1.0", service: ownService, latestFromDaemon: nil, now: start.addingTimeInterval(3))
        #expect(updates.service == .current)
        #expect(restarter.count == 1)
    }

    @Test func aServiceThatKeepsItsOldVersionIsReportedNotRestartedForever() async {
        let restarter = FakeRestarter()
        let updates = center(restarter: restarter)
        let start = Date()
        updates.observe(daemonVersion: "1.0.0", service: ownService, latestFromDaemon: nil, now: start)
        await settle(restarter)
        updates.observe(daemonVersion: "1.0.0", service: ownService, latestFromDaemon: nil, now: start.addingTimeInterval(60))
        guard case .outdated(let installed, let available, let error) = updates.service else {
            Issue.record("expected outdated, got \(updates.service)")
            return
        }
        #expect(installed == "1.0.0" && available == "1.1.0" && error != nil)
        updates.observe(daemonVersion: "1.0.0", service: ownService, latestFromDaemon: nil, now: start.addingTimeInterval(120))
        #expect(restarter.count == 1, "one automatic restart per daemon version")
        updates.updateService()
        await settle(restarter, count: 2)
        #expect(restarter.count == 2)
    }

    @Test func aFailedRestartIsShownAndCanBeRetried() async {
        let restarter = FakeRestarter()
        restarter.result = .failure(InstallerError("boom"))
        let updates = center(restarter: restarter)
        updates.observe(daemonVersion: "1.0.0", service: ownService, latestFromDaemon: nil)
        await settle(restarter)
        #expect(updates.service == .outdated(installed: "1.0.0", available: "1.1.0", error: "boom"))
        restarter.result = .success(())
        updates.updateService()
        await settle(restarter, count: 2)
        #expect(updates.service == .updating(installed: "1.0.0", available: "1.1.0"))
    }

    @Test func onlyThisCopysAppServiceIsRestarted() async {
        let restarter = FakeRestarter()
        let services: [DaemonServiceDTO?] = [
            nil,                                                                  // a daemon before 1.3: classic
            DaemonServiceDTO(kind: .classic),                                     // pulse service install
            DaemonServiceDTO(kind: .app, appBundlePath: "/Users/me/dev/dist/Pulse.app"),  // another copy of Pulse
            DaemonServiceDTO(kind: .app, appBundlePath: nil)                      // started without the launcher's path
        ]
        for service in services {
            let updates = center(restarter: restarter)
            updates.observe(daemonVersion: "1.0.0", service: service, latestFromDaemon: nil)
            #expect(updates.service == .current, "\(String(describing: service))")
        }
        let same = center(app: "1.0.0", restarter: restarter)
        same.observe(daemonVersion: "1.0.0", service: ownService, latestFromDaemon: nil)
        #expect(same.service == .current)
        try? await Task.sleep(for: .milliseconds(30))
        #expect(restarter.count == 0)
    }

    @Test func aDevelopmentBuildRestartsItsOwnServiceToo() async {
        // The service always runs the app's own pulsed: any difference is stale.
        let restarter = FakeRestarter()
        let updates = center(app: "0.0.0-dev", restarter: restarter)
        updates.observe(daemonVersion: "1.2.0", service: ownService, latestFromDaemon: nil)
        await settle(restarter)
        #expect(restarter.count == 1)
    }

    @Test func newReleaseFromTheDaemonCanBeHidden() {
        let updates = center(app: "1.0.0")
        updates.observe(daemonVersion: "1.0.0", latestFromDaemon: "v1.2.0")
        #expect(updates.availableVersion == "1.2.0")
        updates.dismissAvailableVersion()
        #expect(updates.availableVersion == nil)
        #expect(updates.newerVersion == "1.2.0", "About still shows it")
        updates.observe(daemonVersion: "1.0.0", latestFromDaemon: "v1.3.0")
        #expect(updates.availableVersion == "1.3.0", "a newer release shows again")
        updates.observe(daemonVersion: "1.0.0", latestFromDaemon: "v1.0.0")
        #expect(updates.availableVersion == nil)
    }

    @Test func withoutADaemonTheAppChecksItselfDaily() async {
        let updates = center(app: "1.0.0", latest: "v1.0.1")
        let start = Date()
        updates.observe(daemonVersion: nil, latestFromDaemon: nil, now: start)
        for _ in 0..<200 where updates.availableVersion == nil { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(updates.availableVersion == "1.0.1")
        #expect(updates.service == .current)
    }

    @Test func storeFeedsTheUpdateCenter() async {
        // SampleService reports its service at 0.2.4 from /Applications/Pulse.app.
        let restarter = FakeRestarter()
        let store = PulseStore(service: SampleService(), fallback: nil, updates: center(app: "1.0.0", restarter: restarter))
        await store.refresh()
        await settle(restarter)
        #expect(restarter.count == 1)
    }
}
