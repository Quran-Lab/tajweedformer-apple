// Debug builds only: the tests stand in for the Core through StagingHooks.core, which a release build does not have.
#if DEBUG
import Foundation
import QuranLabCore
import XCTest
@testable import TajweedFormer

/// The tokens on the device beside a model's pointer files, an app call's failed attempt kept for its error, a build's
/// own row ended by its accepted lease, trial beats per build, and background windows beside the app's calls.
final class LeaseRowAndTrialMarkTests: XCTestCase {
    typealias P = ProtectedCoreTests
    typealias S = SharedCoreOpenTests

    override func tearDown() {
        TrialBeats.every.withLock { $0 = 20 }
    }

    /// Step 6's tokens on the device: a model folder holds its revisions and, beside them, the plain pointer files
    /// (`current`, `previous`, `pending`) and the system's own files; only the revisions are read, so the tokens are known.
    func testThePointerFilesBesideTheRevisionsAreNotRevisions() throws {
        let store = ModelStore(root: CloudFixtures.storage().appendingPathComponent("models"), verifier: .standard)
        let model = store.root.appendingPathComponent("v4.0")
        let rev = model.appendingPathComponent("rev")
        try FileManager.default.createDirectory(at: rev, withIntermediateDirectories: true)
        let built = try TwoContextBuild.manifest()
        try built.data.write(to: rev.appendingPathComponent(ModelManifest.fileName))
        for pointer in ["current", "previous", "pending", ".DS_Store"] { try Data("rev".utf8).write(to: model.appendingPathComponent(pointer)) }
        XCTAssertEqual(store.tokensOnDevice(), [built.manifest.tokensSHA256])
    }

    /// 24.4 rule 2: an app call's attempt for a build whose lease the Core does not hold keeps its cause (the stage, the
    /// reason, the HTTP status) for the app's error and its report, while its failure goes to that build's own row.
    func testAnAppCallsFailedAttemptKeepsItsCause() async throws {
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
        _ = try? await ProtectedRuntime.appCall { () async throws(RecognizerError) -> LeaseRecord in try await rt.ensureLease(other) }
        let cause = rt.lastFailure.withLock { $0 }?.cause
        XCTAssertEqual(cause?.stage, "lease")
        XCTAssertEqual(cause?.httpStatus, 404, "the answer's status, not a generic cause")
    }

    /// A lease accepted for a build ends that build's own row (a row its failures left while the Core held another
    /// build's lease), so it is no longer judged by failures that came before the lease.
    func testAnAcceptedLeaseEndsTheBuildsOwnRow() async throws {
        let h = SharedCoreOpenTests()
        let b = try await h.build()
        let cloud = b.storage.appendingPathComponent("cloud")
        try FileManager.default.removeItem(at: cloud.appendingPathComponent("lease.json"))
        try FileManager.default.removeItem(at: cloud.appendingPathComponent("lease-builds.json"))
        let rows = cloud.appendingPathComponent("lease-retry-new.json")
        try JSONEncoder().encode([b.manifest.build: LeaseRetry(failures: 2, notBefore: 1)]).write(to: rows)
        let rt = b.make()
        _ = try await rt.renew(b.manifest)
        let left = (try? JSONSerialization.jsonObject(with: Data(contentsOf: rows)) as? [String: Any]) ?? [:]
        XCTAssertNil(left[b.manifest.build], "its own row ended with its lease")
    }

    /// A trial's beats belong to its model and build: a trial of another build that starts while the earlier trial's
    /// beat loop still sleeps gets beats of its own.
    func testATrialOfAnotherBuildGetsItsOwnBeats() async throws {
        TrialBeats.every.withLock { $0 = 0.2 }
        let store = ModelStore(root: CloudFixtures.storage().appendingPathComponent("models"), verifier: .standard)
        try FileManager.default.createDirectory(at: store.root, withIntermediateDirectories: true)
        store.setSentinel(.v4_0, build: "b", stage: .open)
        store.setSentinel(.v4_0, build: "b", stage: nil)
        store.setSentinel(.v4_0, build: "c", stage: .open)
        let first = try XCTUnwrap(store.trialMark(.v4_0)?.beat)
        try await Task.sleep(nanoseconds: 900_000_000)
        let later = try XCTUnwrap(store.trialMark(.v4_0)?.beat)
        XCTAssertGreaterThan(later, first, "the second build's trial beats")
        store.setSentinel(.v4_0, build: "c", stage: nil)
    }

    /// An update's window in the background is never refused for an app call in progress: it runs beside the call (the
    /// call ends the window between files only when it opens a build of its own), so a window started during a long app
    /// call (a model() whose lease attempt waits, a prepareAccelerator) still leases its build.
    func testAWindowDuringAnAppCallStillRuns() async throws {
        let h = SharedCoreOpenTests()
        let b = try await h.build()
        let rt = b.make()
        var other = b.manifest
        other.sha256 = String(repeating: "e", count: 64)
        let inCall = Locked(false)
        let call = Task { @Sendable in
            try? await ProtectedRuntime.appCall { () async throws(RecognizerError) -> Bool in
                inCall.withLock { $0 = true }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                return true
            }
        }
        while !inCall.withLock({ $0 }) { try await Task.sleep(nanoseconds: 10_000_000) }
        let from = b.transport.bodies("v1/model-key").count
        var failure: RecognizerError?
        do throws(RecognizerError) {
            _ = try await rt.underLease(of: other, home: b.manifest, takeWait: 0) { (_: LeaseRecord) async throws(RecognizerError) -> Bool in true }
        } catch {
            failure = error
        }
        _ = await call.value
        XCTAssertNotEqual(failure, .sessionActive, "never refused for the app's call")
        XCTAssertEqual(S.askedBuilds(b, from: from).filter { $0 == other.build }.count, 1, "the window asked its build's lease")
    }

    /// 44.5 item 1 (1.23.3), through `model()`: the app opens a build in use that cannot be leased (its lease ended, none
    /// kept, the server refusing it), and while the open's own lease attempt for it waits, an update's window starts in
    /// the background (as the owed downloads' resume at the Client's start, or an update check). The window runs beside
    /// the app's call and installs the new build; that open fails on the refused lease, and the next model() opens the
    /// new build. A window refused for the app's call (nothing runs it again) left the install with no working model.
    func testModelOfAnUnleasableBuildWithAWindowRacingTheOpen() async throws {
        let t = UpdateTrialTests()
        let (a, b, _, client, cloud) = try await t.installedA()
        defer { client.close() }
        typealias U = UpdateTrialTests
        U.kept.withLock { _ = $0.remove(a.build) }
        StagingHooks.standInLeased.withLock { _ = $0.remove(a.build) }
        StagingHooks.standInRefused.withLock { _ = $0.insert(a.build) }
        U.standIn(lease: { (m: ModelManifest) throws in
            guard m.build == a.build else { return }
            Thread.sleep(forTimeInterval: 1.5)
            throw RecognizerError.serverRejected(status: 404, code: "build_unknown", message: "")
        })
        let open = Task { () -> String? in
            do throws(TajweedError) { return try await client.model().folder.revision } catch { return nil }
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        _ = await cloud.checkForUpdate()
        let first = await open.value
        XCTAssertNotEqual(first, "update-a", "the build in use cannot be leased")
        let next = try await client.model()
        XCTAssertEqual(next.folder.revision, "update-b", "the window ran beside the app's call: the new build opens")
        XCTAssertEqual(cloud.store.currentRevision(.v4_0), "update-b")
    }
}
#endif
