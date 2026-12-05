import Foundation
import PulseClient
import PulseProtocol
import Testing
@testable import PulseUI

/// The app holds the daemon's fan lease while it runs, so quitting or crashing
/// hands the fans back to macOS, unless "Keep curves running" is on.
@MainActor
struct FanLeaseStoreTests {
    private func store(_ service: SampleService, keepRunning: Bool = false) -> PulseStore {
        PulseStore(service: service, fallback: nil, keepCurvesRunning: { keepRunning })
    }

    @Test func theFirstRefreshTakesTheLease() async {
        let service = SampleService()
        let store = store(service)
        await store.refresh()
        #expect(service.leaseActions == [.hold])
        #expect(store.telemetry?.fanLease?.held == true)
        #expect(store.fanLeaseSupported)

        await store.refresh()
        #expect(service.leaseActions == [.hold], "held: nothing more to ask")
    }

    @Test func aPausedCurveShowsAsRunningAtOnce() async {
        let service = SampleService(profile: "night")
        try? service.setFanLease(.hold)
        service.dropConnection()  // Pulse was quit: the daemon paused Night
        #expect((try? service.telemetry())?.profile == "auto")

        let store = store(service)
        await store.refresh()

        #expect(store.activeProfile == "night", "never shown as Auto for a poll")
    }

    @Test func theLeaseIsTakenAgainAfterTheDaemonRestarts() async {
        let service = SampleService()
        let store = store(service)
        await store.refresh()

        service.dropConnection()  // upgrade, crash or kill -9 of the daemon
        await store.refresh()

        #expect(service.leaseActions == [.hold, .hold])
        #expect(store.telemetry?.fanLease?.held == true)
    }

    @Test func keepCurvesRunningGivesTheLeaseUp() async {
        let service = SampleService()
        let holding = store(service)
        await holding.refresh()

        let keeping = store(service, keepRunning: true)
        await keeping.refresh()
        #expect(service.leaseActions == [.hold, .keepRunning])
        #expect(keeping.telemetry?.fanLease?.followsApp == false)

        await keeping.refresh()
        #expect(service.leaseActions == [.hold, .keepRunning], "already running on its own")
    }

    @Test func turningTheSettingOffTakesTheLeaseAgain() async {
        let service = SampleService()
        let defaults = LockedFlag(true)
        let store = PulseStore(service: service, fallback: nil, keepCurvesRunning: { defaults.value })
        await store.refresh()
        #expect(service.leaseActions.isEmpty, "never held: nothing to give up")

        defaults.value = false
        await store.fanLeaseSettingChanged()
        #expect(service.leaseActions.last == .hold)
    }

    @Test func anOlderDaemonIsNeverAskedAndTheSettingIsOff() async {
        let service = SampleService()
        service.leaseSupported = false
        let store = store(service)
        await store.refresh()
        #expect(service.leaseActions.isEmpty)
        #expect(!store.fanLeaseSupported)
        #expect(store.activeProfile == "balanced")
    }

    @Test func aRefusedLeaseIsRetriedOnlyAfterAWhile() async {
        let service = SampleService()
        service.leaseFails = true
        let store = store(service)
        let start = Date()
        await store.refresh(now: start)
        await store.refresh(now: start.addingTimeInterval(10))
        #expect(service.leaseActions.isEmpty)
        #expect(store.daemonState.isConnected, "readings still flow")

        service.leaseFails = false
        await store.refresh(now: start.addingTimeInterval(20))
        #expect(service.leaseActions.isEmpty, "waits for the retry interval")
        await store.refresh(now: start.addingTimeInterval(PulseStore.leaseRetryInterval + 1))
        #expect(service.leaseActions == [.hold])
    }

    @Test func quittingReleasesTheLease() async {
        let service = SampleService()
        let store = store(service)
        await store.refresh()
        store.start()

        await store.prepareForQuit()

        #expect(service.leaseActions == [.hold, .release])
        #expect((try? service.telemetry())?.profile == "auto", "macOS has the fans")
        await store.refresh()
        #expect(service.leaseActions == [.hold, .release], "nothing takes it back while quitting")
    }

    @Test func quittingWithCurvesKeptRunningReleasesNothing() async {
        let service = SampleService()
        let store = store(service, keepRunning: true)
        await store.refresh()
        await store.prepareForQuit()
        #expect(!service.leaseActions.contains(.release))
        #expect((try? service.telemetry())?.profile == "balanced")
    }

    @Test func quittingDuringAStressTestLetsItRestoreTheProfileFirst() async {
        let service = SampleService(profile: "night")
        let store = store(service)
        await store.refresh()
        let model = StressTestModel(profile: "night", title: "Night", service: nil, store: store)
        store.stressTestDidStart(model)
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(200))
            store.stressTestDidEnd(model)  // the runner restored the profile
        }

        await store.prepareForQuit()

        #expect(store.stressTest == nil)
        #expect(service.leaseActions == [.hold, .release])
    }

    @Test func leaseActionMatchesTheSetting() {
        let held = FanLeaseDTO(held: true, followsApp: true, holders: 1)
        let free = FanLeaseDTO(held: false, followsApp: false, holders: 0)
        let otherApp = FanLeaseDTO(held: false, followsApp: true, holders: 1)
        #expect(PulseStore.leaseAction(for: held, keepCurvesRunning: false) == nil)
        #expect(PulseStore.leaseAction(for: free, keepCurvesRunning: false) == .hold)
        #expect(PulseStore.leaseAction(for: otherApp, keepCurvesRunning: false) == .hold)
        #expect(PulseStore.leaseAction(for: held, keepCurvesRunning: true) == .keepRunning)
        #expect(PulseStore.leaseAction(for: otherApp, keepCurvesRunning: true) == .keepRunning)
        #expect(PulseStore.leaseAction(for: free, keepCurvesRunning: true) == nil)
    }

    @Test func aWedgedReleaseNeverHoldsUpTheQuit() async {
        let start = Date()
        await PulseStore.wait(atMost: 0.2) { Thread.sleep(forTimeInterval: 3) }
        #expect(Date().timeIntervalSince(start) < 2)
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Bool
    init(_ value: Bool) { stored = value }
    var value: Bool {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
