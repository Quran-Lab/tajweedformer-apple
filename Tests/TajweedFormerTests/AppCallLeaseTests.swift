// Debug builds only: the tests stand in for the Core through StagingHooks.core, which a release build does not have.
#if DEBUG
import Foundation
import QuranLabCore
import XCTest
@testable import TajweedFormer

/// The app's calls and an update's window: one 10 s for every wait of a model() call, each
/// lease attempt with its own 10 s, a build's failed attempts kept in its own row and never told to the Core for another
/// build's lease, files that are damaged written anew, and the tokens on the device read from the manifests that parse.
final class AppCallLeaseTests: XCTestCase {
    typealias U = UpdateTrialTests
    typealias S = SharedCoreOpenTests

    override func tearDown() {
        NoWaitHarness.tearDown()
        U.events.withLock { $0 = [] }
        U.kept.withLock { $0 = [] }
        U.issues.withLock { $0 = [] }
    }

    /// 44.7 item 3, through `model()`: an update's window that does not end for 16 s (one install that long) meets the
    /// app's model(): its lease and its warm-up each end windows, and both share one 10 s.
    func testModelDuringAWindowWaitsTenSecondsInAll() async throws {
        let t = UpdateTrialTests()
        let (_, b, _, client, cloud) = try await t.installedA()
        defer { client.close() }
        let installs = Locked(0)
        U.standIn(install: { (m: ModelManifest) throws in
            guard m.build == b.build else { return }
            let n = installs.withLock { (v: inout Int) -> Int in
                v += 1
                return v
            }
            if n == 1 { Thread.sleep(forTimeInterval: 16) }
        })
        let update = Task { await cloud.checkForUpdate() }
        let end = Date().addingTimeInterval(20)
        while installs.withLock({ $0 }) == 0, Date() < end { try await Task.sleep(nanoseconds: 20_000_000) }
        let t0 = Date()
        _ = try await client.model()
        let took = Date().timeIntervalSince(t0)
        _ = await update.value
        XCTAssertLessThan(took, 13, "one 10 s for the whole model() (\(took) s)")
    }

    /// 44.6 item 6, 18.4.7.1: a failed attempt for a build whose lease the Core does not hold (another build's in force)
    /// is that build's own: its own row, never the row of the build the Core holds, and never told to the Core (which
    /// would end that other lease's grace); and each build is judged by its own row.
    func testAFailedAttemptOfAnotherBuildIsItsOwn() async throws {
        let h = SharedCoreOpenTests()
        let b = try await h.build()
        var other = b.manifest
        other.sha256 = String(repeating: "e", count: 64)
        let answer = b.transport.answer
        b.transport.answer = { (r: URLRequest, n: Int) -> HTTPClient.Response in
            let o = r.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            if o?["build"] as? String == other.build { return P.response(404, ["error": "build_unknown"]) }
            return answer(r, n)
        }
        let rt = b.make()
        let told = CoreHost.attemptsTold.withLock { $0 }
        _ = try? await ProtectedRuntime.appCall { () async throws(RecognizerError) -> LeaseRecord in try await rt.ensureLease(other) }
        XCTAssertEqual(CoreHost.attemptsTold.withLock { $0 }, told, "not told to the Core, which holds another build's lease")
        let cloud = b.storage.appendingPathComponent("cloud")
        XCTAssertFalse(FileManager.default.fileExists(atPath: cloud.appendingPathComponent("lease-retry.json").path),
                       "the held build's row untouched")
        let rows = try JSONSerialization.jsonObject(with: Data(contentsOf: cloud.appendingPathComponent("lease-retry-new.json"))) as? [String: Any]
        XCTAssertNotNil(rows?[other.build], "its own row")
        XCTAssertTrue(rt.cannotBeLeased(other), "judged by its own row")
        XCTAssertFalse(rt.cannotBeLeased(b.manifest))
    }

    /// 44.5 item 1: each build is judged by its own row: failures in the row of the build the Core holds say nothing of
    /// another build's lease.
    func testABuildIsJudgedByItsOwnRow() async throws {
        let h = SharedCoreOpenTests()
        let b = try await h.build()
        let rows = b.storage.appendingPathComponent("cloud/lease-retry.json")
        try JSONEncoder().encode(LeaseRetry(failures: 3, notBefore: 1)).write(to: rows)
        let rt = b.make()
        var other = b.manifest
        other.sha256 = String(repeating: "e", count: 64)
        XCTAssertFalse(rt.cannotBeLeased(other), "no failed attempt of its own")
    }

    /// 18.4.7.1, 44.7 item 3: the waits of an app call take what is left of its 10 s, and its lease attempt then gets its
    /// own 10 s: here a window holds the Core for 11 s, and the attempt that follows gets its answer in about a second.
    func testTheLeaseAttemptGetsItsOwnTenSeconds() async throws {
        let h = SharedCoreOpenTests()
        let b = try await h.build()
        let cloud = b.storage.appendingPathComponent("cloud")
        try FileManager.default.removeItem(at: cloud.appendingPathComponent("lease.json"))
        try FileManager.default.removeItem(at: cloud.appendingPathComponent("lease-builds.json"))
        let answer = b.transport.answer
        b.transport.answer = { (r: URLRequest, n: Int) -> HTTPClient.Response in
            if r.url?.path.hasSuffix("v1/model-key") == true { Thread.sleep(forTimeInterval: 1) }
            return answer(r, n)
        }
        let rt = b.make()
        var other = b.manifest
        other.sha256 = String(repeating: "e", count: 64)
        // a window of another build holds the folder's Core for 11 s
        let held = LeaseWindows.of(b.storage)
        _ = await held.enter(other.build)
        let release = Task { @Sendable in
            try? await Task.sleep(nanoseconds: 11_000_000_000)
            await held.leave()
        }
        let t0 = Date()
        var failure: RecognizerError?
        do throws(RecognizerError) {
            _ = try await ProtectedRuntime.appCall { () async throws(RecognizerError) -> LeaseRecord in try await rt.ensureLease(b.manifest) }
        } catch {
            failure = error
        }
        _ = await release.value
        XCTAssertNil(failure, "the attempt got its answer within its own 10 s: \(failure.map { "\($0)" } ?? "")")
        XCTAssertLessThan(Date().timeIntervalSince(t0), 16)
    }

    /// A file of rows or of kept leases that is damaged (not what the SDK writes) is written anew at the next failure or
    /// keep; only one that cannot be read now is left as it is.
    func testADamagedRowsFileIsWrittenAnew() async throws {
        let h = SharedCoreOpenTests()
        let b = try await h.build()
        let rt = b.make()
        let rows = b.storage.appendingPathComponent("cloud/lease-retry-new.json")
        try Data("not json".utf8).write(to: rows)
        var other = b.manifest
        other.sha256 = String(repeating: "e", count: 64)
        _ = try? await rt.underLease(of: other, home: b.manifest, takeWait: 0) { (_: LeaseRecord) async throws(RecognizerError) -> Bool in true }
        let read = try? JSONSerialization.jsonObject(with: Data(contentsOf: rows)) as? [String: Any]
        XCTAssertNotNil(read?[other.build], "written anew with the failing build's row")
    }

    /// Step 6's tokens on the device: a manifest that reads and does not parse (another format, a damaged file) names no
    /// tokens; only one that cannot be read now makes them unknown.
    func testAManifestThatDoesNotParseNamesNoTokens() throws {
        let store = ModelStore(root: CloudFixtures.storage().appendingPathComponent("models"), verifier: .standard)
        let dir = store.root.appendingPathComponent("v4.0/rev")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: dir.appendingPathComponent(ModelManifest.fileName))
        XCTAssertEqual(store.tokensOnDevice(), [], "known: no tokens")
    }

    typealias P = ProtectedCoreTests
}
#endif
