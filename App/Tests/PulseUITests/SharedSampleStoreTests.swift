import Foundation
import PulseClient
import PulseProtocol
import Testing
@testable import PulseUI

/// The app shows the daemon's shared sample as it is: the same smoothing,
/// memory and timing as `pulse status`.
@MainActor
struct SharedSampleStoreTests {
    @Test func pollsJustAfterTheDaemonsNextRead() async {
        let service = SampleService()
        let now = Date()
        service.nextSampleAt = now.addingTimeInterval(1.3)
        let store = PulseStore(service: service, fallback: nil, memory: { .sample })
        await store.refresh(now: now)
        #expect(store.pollInterval(now: now) == .milliseconds(1450))
        #expect(store.pollInterval(now: now.addingTimeInterval(2)) == .milliseconds(250),
                "a late read is asked for again soon")
    }

    @Test func showsTheDaemonsSmoothedGroupsWithoutSmoothingAgain() async {
        let service = SampleService()
        service.smoothedGroups = [SmoothedGroupDTO(group: "Tp", averageCelsius: 51.2, maximumCelsius: 63.7)]
        let store = PulseStore(service: service, fallback: nil, memory: { .sample })
        let start = Date()
        for second in 0..<5 {
            await store.refresh(now: start.addingTimeInterval(TimeInterval(second * 2)))
        }
        #expect(store.cpu?.averageCelsius == 51.2)
        #expect(store.cpu?.maximumCelsius == 63.7)
        #expect(store.menuBar.cpuAverage == 51)
        #expect(store.menuBar.cpuMaximum == 64)
        #expect(store.history.last?.cpuAverage == 51.2, "the popover chart shows the same values")
        #expect(store.gpu?.averageCelsius != nil, "a group the daemon did not smooth keeps its raw summary")
    }

    @Test func memoryComesFromTheSample() async {
        let service = SampleService()
        let sampled = MemoryStatus(totalBytes: 32 * MemoryStatus.gigabyte, appBytes: 10 * MemoryStatus.gigabyte, wiredBytes: 0,
                                   compressedBytes: 0, swapUsedBytes: 0, swapTotalBytes: 0)
        service.memory = sampled
        let store = PulseStore(service: service, fallback: nil, memory: { .sample })
        await store.refresh()
        #expect(store.memory == sampled)

        service.memory = nil
        await store.refresh()
        #expect(store.memory == .sample, "an older daemon: the app reads memory itself")
    }
}
