// Debug builds only: the tests stand in for the Core through StagingHooks.core, which a release build does not have.
#if DEBUG
import Foundation
import XCTest
@testable import TajweedFormer

/// An update's window and the install's attestation, through what the code makes readable: no window beside an
/// attestation under way, and the network's return not used up during a window.
final class LeaseRowAndTrialMarkSeamTests: XCTestCase {
    typealias S = SharedCoreOpenTests

    /// An attestation under way makes a new install key, and the kept leases are bound to the key: no window starts
    /// beside it (not now, nothing leased).
    func testNoWindowBesideAnAttestation() async throws {
        let h = SharedCoreOpenTests()
        let b = try await h.build()
        let rt = b.make()
        var other = b.manifest
        other.sha256 = String(repeating: "e", count: 64)
        let running = Task { () -> Void in try? await Task.sleep(nanoseconds: 2_000_000_000) }
        rt.attesting.withLock { $0 = running }
        defer {
            running.cancel()
            rt.attesting.withLock { $0 = nil }
        }
        let from = b.transport.bodies("v1/model-key").count
        var failure: RecognizerError?
        do throws(RecognizerError) {
            _ = try await rt.underLease(of: other, home: b.manifest, takeWait: 0) { (_: LeaseRecord) async throws(RecognizerError) -> Bool in true }
        } catch {
            failure = error
        }
        XCTAssertNotNil(failure, "not now")
        XCTAssertEqual(S.askedBuilds(b, from: from), [], "nothing leased")
    }

    /// The network's return during a window does nothing, and its once-a-minute try is kept for the window's end.
    func testTheNetworksReturnIsNotUsedUpDuringAWindow() async throws {
        let h = SharedCoreOpenTests()
        let b = try await h.build()
        let rt = b.make()
        LeaseWindows.began(b.storage)
        rt.networkBack()
        LeaseWindows.ended(b.storage)
        XCTAssertNil(rt.lastNetworkTry.withLock { $0 }, "kept for after the window")
        rt.networkBack()
        XCTAssertNotNil(rt.lastNetworkTry.withLock { $0 })
    }
}
#endif
