// Debug builds only: the tests stand in for the Core through StagingHooks.core, which a release build does not have.
#if DEBUG
import Foundation
import XCTest
@testable import TajweedFormer

/// The app's calls and an update's window, through what the code makes testable: a window's lease never becomes the
/// build the background follows, and a trial's beat stops with its trial and at its longest.
final class AppCallLeaseSeamTests: XCTestCase {
    override func tearDown() {
        TrialBeats.every.withLock { $0 = 20 }
    }

    /// A window's lease (another build's, under `underLease`) never becomes the build the background's attestation and
    /// renewal follow (`lastManifest`): no attestation work runs for it outside the window.
    func testAWindowsLeaseIsNotTheBuildTheBackgroundFollows() async throws {
        let h = SharedCoreOpenTests()
        let b = try await h.build()
        let rt = b.make()
        _ = try await rt.ensureLease(b.manifest)
        XCTAssertEqual(rt.lastManifest.withLock { $0 }?.build, b.manifest.build)
        var other = b.manifest
        other.sha256 = String(repeating: "e", count: 64)
        _ = try? await rt.underLease(of: other, home: b.manifest, takeWait: 0) { (_: LeaseRecord) async throws(RecognizerError) -> Bool in true }
        XCTAssertEqual(rt.lastManifest.withLock { $0 }?.build, b.manifest.build, "still the build in use")
    }

    /// A trial's beat is set only while the record is this process's trial of that build, running: a beat after the
    /// sentinel was cleared never sets it running again; and a trial longer than `TrialMark.maxSeconds` is no longer under
    /// way, beat or not.
    func testATrialsBeatNeverOutlivesItsTrial() async throws {
        TrialBeats.every.withLock { $0 = 0.1 }
        let store = ModelStore(root: CloudFixtures.storage().appendingPathComponent("models"), verifier: .standard)
        try FileManager.default.createDirectory(at: store.root, withIntermediateDirectories: true)
        store.setSentinel(.v4_0, build: "b", stage: .open)
        XCTAssertTrue(store.beat(.v4_0, build: "b"))
        XCTAssertFalse(store.beat(.v4_0, build: "c"), "another build's record")
        store.setSentinel(.v4_0, build: "b", stage: nil)
        XCTAssertFalse(store.beat(.v4_0, build: "b"), "cleared: no beat")
        XCTAssertEqual(store.trialMark(.v4_0)?.running, false, "never set running again")
        // a trial past its longest is not under way, whatever its beat
        var m = TrialMark(build: "b")
        m.running = true
        m.pid = getppid()
        m.beat = Date().timeIntervalSince1970
        m.started = Date().timeIntervalSince1970 - TrialMark.maxSeconds - 1
        XCTAssertFalse(m.underWayElsewhere(now: Date()))
        m.started = Date().timeIntervalSince1970 - 10
        XCTAssertTrue(m.underWayElsewhere(now: Date()))
    }
}
#endif
