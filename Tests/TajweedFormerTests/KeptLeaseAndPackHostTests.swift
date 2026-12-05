// Debug builds only: the tests stand in for the Core through StagingHooks.core, which a release build does not have.
#if DEBUG
import Foundation
import XCTest
@testable import TajweedFormer

/// SDK 4.1.0 kept leases, the reference pack's hosts and protection class, and a take's pending entry, each through a
/// function or seam its fix made testable. Each test says what the SDK did before the fix.
final class KeptLeaseAndPackHostTests: XCTestCase {
    override func tearDown() {
        NoWaitHarness.tearDown()
        ReferenceFullTests.packGets.withLock { $0 = 0 }
    }

    /// The kept leases hold three builds, and the build in use's (the build the refresh follows) is never the one
    /// evicted, however old. Before this fix the oldest by issue time went, the build in use's too.
    func testTheBuildInUsesKeptLeaseIsNeverEvicted() throws {
        let storage = CloudFixtures.storage()
        let rt = ProtectedRuntime(storage: storage, server: nil, keys: InstallKeyring(storage: storage))
        let folder = try ModelOpenReportTests.testFolder()
        rt.refreshIfDue(folder)
        let home = folder.manifest.build
        let now = Int64(Date().timeIntervalSince1970)
        func rec(_ build: String, _ iat: Int64) -> LeaseRecord {
            LeaseRecord(build: build, base: "https://cdn.quranlab.ai/models/x/", expiresAt: now + 86_400, refreshAfter: now + 3600, issuedAt: iat)
        }
        rt.keepLease(rec(home, now - 1000), Data([1]), manifest: nil)
        for (i, b) in ["b", "c", "d"].map({ String(repeating: $0, count: 40) }).enumerated() {
            rt.keepLease(rec(b, now - 900 + Int64(i)), Data([2]), manifest: nil)
        }
        let kept = try JSONDecoder().decode([String: CachedLease].self, from: Data(contentsOf: storage.appendingPathComponent("cloud/lease-builds.json")))
        XCTAssertEqual(kept.count, 3)
        XCTAssertNotNil(kept[home], "the build in use's stays")
        XCTAssertNil(kept[String(repeating: "b", count: 40)], "the oldest other goes")
    }

    /// 43.2: the pack is asked of each host in turn, and a 404 (with a JSON error too: a standby may not hold the pack
    /// yet) or bytes that are not the pack's ask the next; one request per host, no hedge. Before this fix the request
    /// went through the `models` role's failover, where a 404 with a JSON `error` was a refusal that ended it.
    func testThePackIsAskedOfTheNextHostAfterA404() async throws {
        let pack = Data("the pack".utf8)
        let h = [URL(string: "https://cdn.quranlab.ai")!, URL(string: "https://cdn-b.tajweedformer.com")!, URL(string: "https://cdn-g.tajweedformer.com")!]
        let asked = Locked<[String]>([])
        let got = try await ReferencePacks.download(hosts: h, path: "/reference/hafs/x/expected_tj3.zfx.gz", gzSize: Int64(pack.count),
                                                    check: { $0 == pack }) {
            (r: URLRequest) async throws(CloudError) -> HTTPClient.Response in
            let host = r.url?.host ?? ""
            asked.withLock { $0.append(host) }
            XCTAssertEqual(r.url?.path, "/reference/hafs/x/expected_tj3.zfx.gz")
            XCTAssertNil(r.value(forHTTPHeaderField: "x-qlab-key"), "no key")
            if host == "cdn.quranlab.ai" { return HTTPClient.Response(status: 404, headers: [:], body: Data(#"{"error":"not_found"}"#.utf8)) }
            if host == "cdn-b.tajweedformer.com" { return HTTPClient.Response(status: 200, headers: [:], body: Data("other".utf8)) }
            return HTTPClient.Response(status: 200, headers: [:], body: pack)
        }
        XCTAssertEqual(got, pack)
        XCTAssertEqual(asked.withLock { $0 }, h.map { $0.host! }, "each host once, in order")
        // every host without it: the last failure
        do {
            _ = try await ReferencePacks.download(hosts: Array(h.prefix(2)), path: "/p", gzSize: 8, check: { _ in false }) {
                (_: URLRequest) async throws(CloudError) -> HTTPClient.Response in HTTPClient.Response(status: 404, headers: [:], body: Data())
            }
            XCTFail("no host has it")
        } catch {
            XCTAssertEqual(ErrorCause.of(try XCTUnwrap(error as? CloudError).recognizerError, stage: "download").httpStatus, 404)
        }
    }

    /// 17.6, 22.8 item 4: a take's pending entry is saved before the Core's take begins, and taken back when the Core
    /// refuses the begin. Before this fix the Core's begin came first, so a kill in between left a take the recovery
    /// closed blank, never counted.
    func testATakesPendingEntryIsSavedBeforeTheCoresBegin() {
        let order = Locked<[String]>([])
        XCTAssertTrue(RecitedDecision.open(take: 7, pending: { order.withLock { $0.append("pending") } },
                                           begin: { order.withLock { $0.append("begin") }; return true },
                                           dropped: { order.withLock { $0.append("dropped") } }))
        XCTAssertEqual(order.withLock { $0 }, ["pending", "begin"])
        order.withLock { $0 = [] }
        XCTAssertFalse(RecitedDecision.open(take: 8, pending: { order.withLock { $0.append("pending") } },
                                            begin: { order.withLock { $0.append("begin") }; return false },
                                            dropped: { order.withLock { $0.append("dropped") } }))
        XCTAssertEqual(order.withLock { $0 }, ["pending", "begin", "dropped"])
    }

    /// On an iPhone: the pack's folder and table have the class "complete until first user authentication",
    /// read back from the file system, so words() reads with the phone locked. A Mac does not tell the classes apart.
    func testThePackIsReadableWhileTheDeviceIsLocked() async throws {
        #if os(iOS) && !targetEnvironment(simulator)
        let storage = CloudFixtures.storage()
        let (client, model) = try await TrialWindowAndPackStoreTests().packClient(storage)
        defer { client.close() }
        try await XCTUnwrap(model.reference).fetch()
        let file = try TrialWindowAndPackStoreTests.stored(storage)
        for u in [file, file.deletingLastPathComponent(), storage.appendingPathComponent("reference")] {
            let c = (try FileManager.default.attributesOfItem(atPath: u.path))[.protectionKey] as? FileProtectionType
            XCTAssertEqual(c, .completeUntilFirstUserAuthentication, u.lastPathComponent)
        }
        #else
        throw XCTSkip("only a device tells the protection classes apart")
        #endif
    }

    /// Contract 1.23.2 (43.4.1, 43.4.2): with the config naming a pack of other tokens (a new build's, pending), the pack
    /// in force is the stored pack of the model's tokens: isDownloaded says so, fetch() asks nothing, words() read it;
    /// with none stored, fetch() is pack_mismatch (verify, incompatible) and asks nothing.
    func testAPackNamedForOtherTokensFetchesNothing() async throws {
        let storage = CloudFixtures.storage()
        NoWaitHarness.setUp(connection: .unmetered)
        let table = try Data(contentsOf: try ReferenceFullTests.dir.appendingPathComponent("table.zfx"))
        let made = ReferenceFullTests.packConfig(table)
        var extra = made.0
        let gz = made.2
        // the config's pack names other tokens than the model's
        var ref = try XCTUnwrap(extra["reference"] as? [String: Any])
        ref["tokens_sha256"] = String(repeating: "ab", count: 32)
        extra["reference"] = ref
        let built = try TwoContextBuild.manifest()
        let config = CloudFixtures.config(models: ["Quran-Lab/tajweedformer-v4": built.build], extra: extra)
        let routes = CloudFixtures.server(config: config, extra: { (s: StubProtocol.Seen) -> StubProtocol.Reply? in
            if s.url.path.hasPrefix("/reference/") {
                ReferenceFullTests.packGets.withLock { $0 += 1 }
                return StubProtocol.Reply(status: 200, headers: [:], body: gz)
            }
            guard let p = TwoContextBuild.path(s) else { return nil }
            if p == ModelManifest.fileName { return StubProtocol.Reply(status: 200, headers: ["content-type": "application/json"], body: built.data) }
            guard let d = TwoContextBuild.data(p) else { return StubProtocol.Reply(status: 404) }
            return ModelDownloadTests.served(s, data: d)
        })
        StubProtocol.reset(routes)
        let client = try NoWaitHarness.client(storage)
        defer { client.close() }
        let model = try await client.model()
        // nothing stored: no reference for this build (no own table, no pack of its tokens)
        XCTAssertNil(model.reference)
        // a stored pack of the model's tokens (the build in use's): in force
        let sha = ReferencePacks.sha256(table)
        let file = ReferencePacks(storage: storage).file("hafs", sha)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try table.write(to: file)
        let r = try XCTUnwrap(model.reference)
        XCTAssertTrue(r.isDownloaded)
        try await r.fetch()
        XCTAssertEqual(ReferenceFullTests.packGets.withLock { $0 }, 0, "nothing asked")
        XCTAssertEqual(try r.words(surah: 1, ayah: 1).count, 4)
        // none stored: pack_mismatch, incompatible, nothing asked
        try FileManager.default.removeItem(at: file)
        do {
            try await r.fetch()
            XCTFail("the named pack is for other tokens")
        } catch {
            XCTAssertEqual([error.cause?.stage, error.cause?.reason, error.cause?.errorCode], ["verify", "incompatible", "pack_mismatch"])
        }
        XCTAssertEqual(ReferenceFullTests.packGets.withLock { $0 }, 0)
    }
}
#endif
