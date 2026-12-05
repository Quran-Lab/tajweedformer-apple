import Foundation
import XCTest
@testable import TajweedFormer

/// SDK 4.1.0: a take the Neural Engine runs feeds the Core's recited journal from its own stream, on the accelerator's
/// queue, after the chunk it ran (`TajweedRecognizer.recitedFeed`), and its last units at the take's end within a bound
/// (`AcceleratorExecutor.perform`). The feed itself needs the Core and a Neural Engine: E410Tests'
/// testANeuralEngineTakeIsMeasured shows it on the iPhone.
final class AcceleratorRecitedTests: XCTestCase {
    func testPerformRunsAfterTheQueuedCallsAndWaitsForIt() {
        let exec = AcceleratorExecutor(FakeAccelerator())
        let order = Locked<[String]>([])
        exec.enqueue { _ in
            Thread.sleep(forTimeInterval: 0.2)
            order.withLock { $0.append("chunk") }
        }
        XCTAssertTrue(exec.perform(timeout: 2) { _ in order.withLock { $0.append("feed") } })
        XCTAssertEqual(order.withLock { $0 }, ["chunk", "feed"], "after the chunk queued before it, and waited for")
    }

    func testPerformIsBounded() {
        let exec = AcceleratorExecutor(FakeAccelerator())
        let t0 = Date()
        XCTAssertFalse(exec.perform(timeout: 0.1) { _ in Thread.sleep(forTimeInterval: 1) }, "a feed that does not end in time")
        XCTAssertLessThan(Date().timeIntervalSince(t0), 0.9)
    }
}
