// Debug builds only: the tests stand in for the Core through StagingHooks, which a release build does not have.
#if DEBUG
import Foundation
import QuranLabCore
import XCTest
@testable import TajweedFormer

/// SDK 4.1.0: an open the Core refuses for the lease it holds, another build's (`QLC_E_LEASE` with `QLC_D_LEASE_KEY_ID`),
/// leases the folder's own build again and opens once more. Seen with Apple SDK 4.0.5 after a move to a new build:
/// `download_failed`, "the lease was refused by the Core (qlc_model_open, detail 6); a new one is needed": the update
/// had leased the new build while the old one was the app's model. And a lease of another build waits for an update's
/// window (`LeaseWindow`), so it never takes the lease from under its installs.
final class OtherBuildLeaseTests: XCTestCase {
    static let otherBuilds = CoreFailure(status: Int(QLC_E_LEASE), detail: Int(QLC_D_LEASE_KEY_ID), call: "qlc_model_open").recognizerError

    override func tearDown() {
        StagingHooks.core.withLock { $0 = nil }
        StagingHooks.refuseOpens.withLock { $0 = 0 }
    }

    func testTheRefusalForAnotherBuildsLeaseIsToldApart() {
        XCTAssertEqual(Self.otherBuilds, .offline("the lease was refused by the Core (qlc_model_open, detail 6); a new one is needed"),
                       "the words of 4.0.5's error reports")
        XCTAssertTrue(CoreFailure.isOtherBuildsLease(Self.otherBuilds))
        XCTAssertTrue(CoreFailure.isOtherBuildsLease(CoreFailure(status: Int(QLC_E_LEASE), detail: Int(QLC_D_LEASE_KEY_ID), call: "qlc_accel_prepare").recognizerError))
        // contract 44.6 item 4: details 5 and 7 are another build's lease too
        for d in [QLC_D_LEASE_BUILD, QLC_D_LEASE_MODEL] {
            XCTAssertTrue(CoreFailure.isOtherBuildsLease(CoreFailure(status: Int(QLC_E_LEASE), detail: Int(d), call: "qlc_model_open").recognizerError), "\(d)")
        }
        for d in [QLC_D_LEASE_SIGNATURE, QLC_D_LEASE_EXPIRED, QLC_D_LEASE_NO_ACCEL, QLC_D_LEASE_INSTALL] {
            XCTAssertFalse(CoreFailure.isOtherBuildsLease(CoreFailure(status: Int(QLC_E_LEASE), detail: Int(d), call: "qlc_model_open").recognizerError), "\(d)")
        }
        XCTAssertFalse(CoreFailure.isOtherBuildsLease(CoreFailure(status: Int(QLC_E_BUSY), detail: Int(QLC_D_LEASE_KEY_ID), call: "qlc_model_open").recognizerError))
        XCTAssertFalse(CoreFailure.isOtherBuildsLease(.offline("no answer [NSURLErrorDomain -1009]")))
    }

    /// The runtime of a test with the Core's stand-in, made the current one; the leases the stand-in gave, by build.
    func runtime() -> (ProtectedRuntime, Locked<[String]>) {
        let leases = Locked<[String]>([])
        StagingHooks.core.withLock {
            $0 = CoreStandIn(lease: { (m: ModelManifest) async throws -> LeaseRecord in
                leases.withLock { $0.append(m.build) }
                let now = Int64(Date().timeIntervalSince1970)
                return LeaseRecord(build: m.build, base: "https://cdn.quranlab.ai/models/x/\(m.build)/", expiresAt: now + 86_400, refreshAfter: now + 3600)
            }, install: { _, _, _ in })
            // a build the stand-in leased keeps its lease (44.5 item 1: a window starts only with the build in use's)
            $0?.kept = { (m: ModelManifest) -> Bool in leases.withLock { $0.contains(m.build) } }
        }
        let storage = CloudFixtures.storage()
        return (ProtectedRuntime(storage: storage, server: nil, keys: InstallKeyring(storage: storage)), leases)
    }

    func testAnOpenRefusedForAnotherBuildsLeaseLeasesItsBuildAgainOnce() async throws {
        let (rt, leases) = runtime()
        let before = ProtectedRuntime.current.withLock { (c: inout ProtectedRuntime?) -> ProtectedRuntime? in defer { c = rt }; return c }
        defer { ProtectedRuntime.current.withLock { $0 = before } }
        let folder = try ModelOpenReportTests.testFolder()
        let calls = Locked(0)
        let opened = try await ProtectedRuntime.asyncOpen(folder, context: "c16_l64") { () async throws(RecognizerError) -> Int in
            let n = calls.withLock { (c: inout Int) -> Int in c += 1; return c }
            if n == 1 { throw Self.otherBuilds }
            return n
        }
        XCTAssertEqual(opened, 2, "opened at the second try")
        XCTAssertEqual(leases.withLock { $0 }, [folder.manifest.build], "the folder's own build leased again, once")
        // a refusal again after it is the call's, with no third try
        calls.withLock { $0 = 0 }
        do {
            _ = try await ProtectedRuntime.asyncOpen(folder, context: "c16_l64") { () async throws(RecognizerError) -> Int in
                calls.withLock { $0 += 1 }
                throw Self.otherBuilds
            }
            XCTFail("the second refusal is the call's")
        } catch {
            XCTAssertEqual(error, Self.otherBuilds)
        }
        XCTAssertEqual(calls.withLock { $0 }, 2)
        // any other failure is the call's at once, with no lease
        leases.withLock { $0 = [] }
        do {
            _ = try await ProtectedRuntime.asyncOpen(folder, context: "c16_l64") { () async throws(RecognizerError) -> Int in throw .sessionActive }
            XCTFail("thrown")
        } catch {
            XCTAssertEqual(error, .sessionActive)
        }
        XCTAssertEqual(leases.withLock { $0 }, [])
    }

    /// A lease of the folder's build that fails ends the call with its own error (a request with no answer is
    /// `needs_connection`'s, not the Core's refusal).
    func testTheLeaseFailureIsTheCalls() async throws {
        let (rt, _) = runtime()
        StagingHooks.core.withLock { $0?.lease = { _ in throw RecognizerError.offline("needs_connection: no answer [NSURLErrorDomain -1009]") } }
        let before = ProtectedRuntime.current.withLock { (c: inout ProtectedRuntime?) -> ProtectedRuntime? in defer { c = rt }; return c }
        defer { ProtectedRuntime.current.withLock { $0 = before } }
        let folder = try ModelOpenReportTests.testFolder()
        do {
            _ = try await ProtectedRuntime.asyncOpen(folder, context: "c16_l64") { () async throws(RecognizerError) -> Int in throw Self.otherBuilds }
            XCTFail("thrown")
        } catch {
            XCTAssertEqual(error, .offline("needs_connection: no answer [NSURLErrorDomain -1009]"))
        }
    }

    /// `leaseAgain` keeps 24.14 item 4's window: within 10 minutes of a refusal for attestation the same error comes back
    /// with no request (before this fix every refused open asked the server again).
    func testLeaseAgainKeepsTheAttestationRefusalsWindow() async throws {
        let lv = try V40.json("lease.json")
        let ecdh = try XCTUnwrap(lv["install_ecdh"] as? [String: Any])
        let key = try XCTUnwrap(SoftwareInstallKey(der: try XCTUnwrap(Data(base64URL: try XCTUnwrap(ecdh["pkcs8_b64u"] as? String)))))
        let transport = ProtectedCoreTests.FakeTransport { (_: URLRequest, _: Int) -> HTTPClient.Response in ProtectedCoreTests.response(503, ["error": "x"]) }
        var server = LeaseServer(transport: transport, apiURL: URL(string: "https://api.quranlab.ai")!, key: "qlk_v1_apps-one_sig",
                                 platform: "ios", token: { (_: Bool) async throws(CloudError) -> String in "qlt_test" },
                                 certify: { (_: any InstallKey) async throws(CloudError) -> String in "x" }, trustedKeys: [])
        server.appRelease = "2.1 (40)"
        let storage = CloudFixtures.storage()
        let refusal = AttestationRefusal(at: Int64(Date().timeIntervalSince1970), appRelease: "2.1 (40)", status: 403,
                                         code: "lease_attestation_required", message: "no")
        JSONFile<AttestationRefusal>(url: storage.appendingPathComponent("cloud/lease-attestation-refusal.json")).write(refusal)
        let rt = ProtectedRuntime(storage: storage, server: server, keys: ProtectedCoreTests.FixedKeys(key),
                                  state: ProtectedCoreTests.MemoryState(), clocks: SystemClocks())
        let m = try ModelOpenReportTests.testFolder().manifest
        do {
            _ = try await rt.leaseAgain(m)
            XCTFail("the remembered refusal")
        } catch {
            XCTAssertEqual(error, refusal.error)
        }
        XCTAssertEqual(transport.requests.count, 0, "no request")
    }

    /// An update's window: a lease of another build waits for its end (at most its limit), one of the window's own
    /// build never does, and windows come one at a time.
    func testALeaseOfAnotherBuildWaitsForAnUpdatesWindow() async throws {
        let w = LeaseWindow()
        let free = await w.wait(otherThan: "a", limit: 5)
        XCTAssertFalse(free, "no window: no wait")
        await w.enter("b")
        var t0 = Date()
        let timedOut = await w.wait(otherThan: "a", limit: 0.3)
        XCTAssertTrue(timedOut)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(t0), 0.29, "waited its limit")
        let own = await w.wait(otherThan: "b", limit: 5)
        XCTAssertFalse(own, "the window's own build goes on")
        Task { try? await Task.sleep(nanoseconds: 200_000_000); await w.leave() }
        t0 = Date()
        let ended = await w.wait(otherThan: "a", limit: 10)
        XCTAssertTrue(ended)
        XCTAssertLessThan(Date().timeIntervalSince(t0), 5, "until the window's end")
        // a second window waits for the first
        await w.enter("b")
        let second = Task { () -> Date in
            await w.enter("c")
            let at = Date()
            await w.leave()
            return at
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        let left = Date()
        await w.leave()
        let entered = await second.value
        XCTAssertGreaterThanOrEqual(entered, left)
        let held = await w.build
        XCTAssertNil(held)
    }

    /// The window is entered within its limit and never after a cancel: an app's call is not held for another window's
    /// whole length.
    func testTheWindowIsEnteredWithinItsLimitAndNotAfterACancel() async throws {
        let w = LeaseWindow()
        let first = await w.enter("b")
        XCTAssertTrue(first)
        let t0 = Date()
        let timedOut = await w.enter("c", limit: 0.3)
        XCTAssertFalse(timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(t0), 3)
        let waiting = Task { await w.enter("c") }
        try await Task.sleep(nanoseconds: 100_000_000)
        waiting.cancel()
        let cancelled = await waiting.value
        XCTAssertFalse(cancelled, "a cancelled caller does not enter")
        await w.leave()
        let entered = await w.enter("c", limit: 1)
        XCTAssertTrue(entered)
        await w.leave()
    }

    /// `underLease`: the update's lease for its work, and the lease of the build whose model is open asked again right
    /// after it (the stand-in keeps no lease, so the put-back asks it); contract 44.5 item 4: nothing is asked again after
    /// a window whose lease the Core did not accept, nor after a stop verified in it.
    func testUnderLeaseHoldsTheCoresLeaseForItsWork() async throws {
        let (rt, leases) = runtime()
        rt.leaseWindowWait = 5
        let a = try ModelOpenReportTests.testFolder().manifest
        var bm = a
        bm.sha256 = String(repeating: "b", count: 64)
        let b = bm
        XCTAssertNotEqual(a.build, b.build)
        StagingHooks.core.withLock { $0?.openManifest = { a } }
        let r = try await rt.underLease(of: b, takeWait: nil) { (r: LeaseRecord) async throws(RecognizerError) -> LeaseRecord in r }
        XCTAssertEqual(r.build, b.build)
        // 44.5 item 1: the open build keeps no lease yet, so it is leased first (its bytes kept), then the update's,
        // then the open build's again
        XCTAssertEqual(leases.withLock { $0 }, [a.build, b.build, a.build], "the open build's, the update's, the open build's again")
        // a stop verified in the window: nothing goes back
        leases.withLock { $0 = [] }
        let storage = rt.storage
        _ = try await rt.underLease(of: b, takeWait: nil) { (r: LeaseRecord) async throws(RecognizerError) -> LeaseRecord in
            LeaseStops.bump(storage)
            return r
        }
        XCTAssertEqual(leases.withLock { $0 }, [b.build], "no put-back after a stop")
        // the new build's lease refused: nothing goes back
        leases.withLock { $0 = [] }
        StagingHooks.core.withLock {
            $0?.lease = { (m: ModelManifest) async throws -> LeaseRecord in
                leases.withLock { $0.append(m.build) }
                throw RecognizerError.serverRejected(status: 404, code: "build_unknown", message: "")
            }
        }
        do {
            _ = try await rt.underLease(of: b, takeWait: nil) { (r: LeaseRecord) async throws(RecognizerError) -> LeaseRecord in r }
            XCTFail("refused")
        } catch {}
        XCTAssertEqual(leases.withLock { $0 }, [b.build], "no put-back after a refused lease")
    }
}
#endif
