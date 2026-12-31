import XCTest
@testable import pulse

final class RunProcessTests: XCTestCase {
    /// A child writing more than the pipe holds (64 KB) blocks until someone
    /// reads. Run off the test thread, so a regression fails instead of hanging.
    func testReadsOutputLargerThanThePipeBuffer() {
        let finished = expectation(description: "runProcess returns")
        DispatchQueue.global().async {
            let output = try? runProcess("/bin/sh", ["-c", "head -c 200000 /dev/zero | tr '\\0' a"])
            XCTAssertEqual(output?.count, 200_000)
            finished.fulfill()
        }
        wait(for: [finished], timeout: 10)
    }
}
