// Debug builds only: the tests stand in for the Core through StagingHooks.core, which a release build does not have.
#if DEBUG
import Foundation
import XCTest
@testable import TajweedFormer

/// SDK 4.1.0 recited-journal feeds after a failover or a late feed, merged pack fetches, and how a take's start or a
/// synchronous open ends an update's window, each through a seam or function its fix made testable. Each test says
/// what the SDK did before the fix.
final class JournalFeedAndWindowTests: XCTestCase {
    override func tearDown() {
        NoWaitHarness.tearDown()
        StagingHooks.takeStartSteps.withLock { $0 = [] }
        TrialBeats.every.withLock { $0 = 20 }
    }

    // MARK: the journal after a partial replay

    /// After a failover whose CPU engine replayed only the take's last chunks, the CPU stream feeds the journal nothing
    /// (it holds a part of the take, and `qlc_recited_feed_stream` replaces the take's units): the journal keeps what the
    /// Neural Engine fed. A failover that replayed the whole take feeds from the CPU stream as before. Before this fix
    /// the partial CPU stream fed the journal.
    func testAPartialReplayFeedsTheJournalNothing() throws {
        func take(failAt: Int, replay: Int?) throws -> TakeRunner {
            let r = TakeRunner(chunkMs: 320, ringSeconds: 60, openCPU: { () throws(RecognizerError) -> any CPUStreamEngine in FakeCPUEngine() })
            r.policy.cpuChunkMs = 1
            r.policy.cpuOpenMs = 1
            r.policy.warmUpAtStart = false
            r.policy.maxReplayChunks = replay
            r.policy.minReplayChunks = replay ?? 5
            let fake = FakeAccelerator(failAt: failAt, failure: .exception)
            try r.start(accelerator: AcceleratorExecutor(fake))
            let audio = fakeRecitation(seconds: 6, seed: 3)
            var i = 0
            while i < audio.count {
                _ = try r.push(Array(audio[i..<min(audio.count, i + 5120)]))
                i += 5120
            }
            return r
        }
        let partial = try take(failAt: 12, replay: 2)
        XCTAssertNotNil(partial.failover)
        XCTAssertFalse(partial.cpuHasWholeTake, "the CPU engine replayed the last chunks only")
        XCTAssertFalse(TajweedRecognizer.cpuFeeds(wholeTake: partial.cpuHasWholeTake), "it feeds the journal nothing")
        let whole = try take(failAt: 2, replay: nil)
        XCTAssertNotNil(whole.failover)
        XCTAssertTrue(whole.cpuHasWholeTake)
        XCTAssertTrue(TajweedRecognizer.cpuFeeds(wholeTake: whole.cpuHasWholeTake), "the whole take replayed: it feeds as before")
        XCTAssertTrue(TajweedRecognizer.cpuFeeds(wholeTake: nil), "a take on the CPU engine from its start")
    }

    // MARK: merged pack fetches

    /// Fetches of the same pack in one store are merged; fetches of different packs are not (each runs, one after the
    /// other). Before this fix they were merged per store: a fetch of a second pack got the first one's outcome and
    /// fetched nothing.
    func testFetchesOfDifferentPacksAreNotMerged() async throws {
        let ran = Locked<[String]>([])
        let gate = Locked(false)
        let store = "/tmp/store-\(UUID().uuidString)"
        func fetch(_ pack: String) -> Task<Bool, Never> {
            Task {
                do throws(TajweedError) {
                    try await PackFetches.run(store: store, pack: pack) { () async throws(TajweedError) in
                        ran.withLock { $0.append("start " + pack) }
                        while !gate.withLock({ $0 }) { try? await Task.sleep(nanoseconds: 10_000_000) }
                        ran.withLock { $0.append("end " + pack) }
                    }
                    return true
                } catch {
                    return false
                }
            }
        }
        let p1 = fetch("p1")
        try await Task.sleep(nanoseconds: 50_000_000)
        let p1again = fetch("p1"), p2 = fetch("p2")
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(ran.withLock { $0 }, ["start p1"], "p2 waits for p1 (one store), the second p1 joins it")
        gate.withLock { $0 = true }
        _ = await (p1.value, p1again.value, p2.value)
        XCTAssertEqual(ran.withLock { $0 }, ["start p1", "end p1", "start p2", "end p2"], "p1 once, then p2 on its own")
    }

    // MARK: a late feed of an ended take

    /// A Neural Engine feed of a take that is no longer the journal's (the end's feed timed out and ran late, a next take
    /// began) is dropped on the accelerator's queue, right before it would feed. Before this fix it fed whatever take was
    /// open (`qlc_recited_feed_stream` names no take).
    func testALateFeedOfAnEndedTakeIsDropped() throws {
        let exec = AcceleratorExecutor(FakeAccelerator())
        let gate = RecitedFeedGate()
        let fed = Locked<[UInt64]>([])
        gate.open(1)
        exec.enqueue { _ in Thread.sleep(forTimeInterval: 0.3) }
        // take 1's end: its last feed waits behind the slow chunk and the bound passes
        XCTAssertFalse(exec.perform(timeout: 0.05) { _ in gate.feed(1) { fed.withLock { $0.append(1) } } })
        gate.close(1)
        gate.open(2)
        XCTAssertTrue(exec.perform(timeout: 2) { _ in gate.feed(2) { fed.withLock { $0.append(2) } } })
        XCTAssertEqual(fed.withLock { $0 }, [2], "take 1's late feed dropped, take 2's fed")
    }

    // MARK: a take's start and the update's window

    /// A take's start ends an update's window (an await) before the take before is decided, so nothing suspends between
    /// that decision and the new take's begin. Before this fix the await came after it.
    func testATakeStartEndsWindowsBeforeTheDecision() async throws {
        let storage = CloudFixtures.storage()
        let build = try TwoContextBuild.manifest()
        NoWaitHarness.setUp(connection: .unmetered)
        NoWaitHarness.serve(manifest: build.data, build: build.build)
        let client = try NoWaitHarness.client(storage)
        defer { client.close() }
        let model = try await client.model()
        StagingHooks.takeStartSteps.withLock { $0 = [] }
        let session = try await model.session()
        await session.cancel()
        XCTAssertEqual(StagingHooks.takeStartSteps.withLock { $0 }, ["endWindows", "settle"])
    }

    // MARK: a synchronous open and a running trial's beat

    /// A synchronous open (units(), which cannot wait) asks an update's window of another build to end between its
    /// files. Before this fix it asked nothing, so the window went on and the open met the other build's lease.
    func testASynchronousOpenAsksTheWindowToEnd() async throws {
        let window = LeaseWindow()
        let entered = await window.enter("b")
        XCTAssertTrue(entered)
        window.askStopNow(otherThan: "a")
        let asked = await window.stopRequested
        XCTAssertTrue(asked)
        await window.leave()
        let again = await window.enter("b")
        XCTAssertTrue(again)
        let fresh = await window.stopRequested
        XCTAssertFalse(fresh, "a new window starts with no ask")
        window.askStopNow(otherThan: "b")
        let own = await window.stopRequested
        XCTAssertFalse(own, "an open of the window's own build asks nothing")
    }

    /// A running trial's beat is set again while it runs, so a trial whose open takes longer than the minute
    /// `TrialMark.underWayElsewhere` allows is never taken by another process for a dead one. Before this fix only each
    /// stage set it.
    func testARunningTrialsBeatGoesOn() async throws {
        TrialBeats.every.withLock { $0 = 0.2 }
        let store = ModelStore(root: CloudFixtures.storage().appendingPathComponent("models"), verifier: .standard)
        try FileManager.default.createDirectory(at: store.root, withIntermediateDirectories: true)
        store.setSentinel(.v4_0, build: "b", stage: .open)
        let first = try XCTUnwrap(store.trialMark(.v4_0)?.beat)
        try await Task.sleep(nanoseconds: 700_000_000)
        let later = try XCTUnwrap(store.trialMark(.v4_0)?.beat)
        XCTAssertGreaterThan(later, first, "beaten again while it runs")
        store.setSentinel(.v4_0, build: "b", stage: nil)
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertNil(store.trialMark(.v4_0)?.beat, "no beat after its end")
    }
}
#endif
