// Debug builds only: the tests stand in for the Core through StagingHooks.core, which a release build does not have.
#if DEBUG
import Foundation
import QuranLabCore
import XCTest
@testable import TajweedFormer

/// SDK 4.1.0 update trials and the reference pack store, on the Client with the Core's stand-in and the stub server: an
/// install refused inside a trial's window, the app's open during a window, a trial under way in another process, a
/// hold read back too far ahead, and how a pack is stored, read and kept. Each test failed before its fix.
final class TrialWindowAndPackStoreTests: XCTestCase {
    typealias U = UpdateTrialTests

    override func tearDown() {
        NoWaitHarness.tearDown()
        U.events.withLock { $0 = [] }
        U.kept.withLock { $0 = [] }
        U.issues.withLock { $0 = [] }
        ReferenceFullTests.packGets.withLock { $0 = 0 }
    }

    // MARK: an install refused inside the window

    /// An install the Core refuses for the build's own files (QLC_E_FILE, QLC_E_MANIFEST) right after this trial's own
    /// downloads is the build's failure (44.4; the vectors install_file_magic_fresh, install_plain_sha256_fresh and
    /// install_manifest_fresh), through the real window: reported once, recorded, its files gone; and the refused file
    /// is not downloaded again inside the window. Every install case of the vectors goes through the window the same way:
    /// its outcome and its hold are the vector's. Before this fix the freshness was decided only after the install
    /// passed, so these were not now, held 6 hours, and the refused file was downloaded twice more.
    func testTheVectorsInstallCasesThroughTheWindow() async throws {
        let v = try V40.json("update_outcomes_44.json")
        let cases = try XCTUnwrap(v["cases"] as? [[String: Any]]).filter {
            $0["stage"] as? String == "install" && ($0["error"] as? [String: Any])?["kind"] as? String == "core"
        }
        XCTAssertGreaterThanOrEqual(cases.count, 6)
        for c in cases {
            let name = try XCTUnwrap(c["name"] as? String)
            let e = try XCTUnwrap(c["error"] as? [String: Any])
            let refusal = CoreFailure(status: try XCTUnwrap(e["core_status"] as? Int), detail: e["core_detail"] as? Int ?? 0, call: "qlc_install").recognizerError
            let t = UpdateTrialTests()
            let (_, b, _, client, cloud) = try await t.installedA()
            U.standIn(install: { (m: ModelManifest) throws in if m.build == b.build { throw refusal } })
            U.events.withLock { $0 = [] }
            _ = await cloud.checkForUpdate()
            let ev = U.events.withLock { $0 }
            let gets = ev.filter { $0.hasPrefix("get b") }
            XCTAssertEqual(gets.count, Set(gets).count, "\(name): no file downloaded again inside the window: \(gets)")
            let expected = try XCTUnwrap(c["expected"] as? String)
            if expected == "failed" {
                XCTAssertEqual(cloud.store.trialFailed(.v4_0), b.build, name)
                XCTAssertEqual(U.issues.withLock { $0 }, ["update_failed \(try XCTUnwrap(c["report_code"] as? String)) \(b.manifest.version)"], name)
                XCTAssertFalse(cloud.store.trialHeld(.v4_0, build: b.build), name)
            } else {
                XCTAssertNil(cloud.store.trialFailed(.v4_0), name)
                XCTAssertEqual(U.issues.withLock { $0 }.filter { $0.hasPrefix("update_failed trial:") }, [], name)
                XCTAssertEqual(cloud.store.trialHeld(.v4_0, build: b.build), (c["hold_s"] as? Int ?? 0) > 0, name)
            }
            client.close()
            NoWaitHarness.tearDown()
            U.kept.withLock { $0 = [] }
            U.issues.withLock { $0 = [] }
        }
    }

    // MARK: the app's open during a window

    /// 44.3, 44.7: the app's open during an update's window ends the window between files: the rest of its installs do
    /// not run, the build in use's lease is put back, and the update is not now with no hold. Before this fix the window
    /// went on (every file installed, the build made pending) while the app's open and the window took the Core's one
    /// lease from each other.
    func testAnAppsOpenDuringAWindowEndsItBetweenFiles() async throws {
        let t = UpdateTrialTests()
        let (a, b, _, client, cloud) = try await t.installedA()
        defer { client.close() }
        let installs = Locked(0)
        U.standIn(install: { (m: ModelManifest) throws in
            guard m.build == b.build else { return }
            installs.withLock { $0 += 1 }
            Thread.sleep(forTimeInterval: 0.5)
        })
        let encrypted = DownloadProfile(context: b.manifest.defaultContext, coreML: false).cpuFiles(b.manifest).filter(\.isEncrypted).count
        XCTAssertGreaterThan(encrypted, 1)
        let update = Task { await cloud.checkForUpdate() }
        let end = Date().addingTimeInterval(20)
        while installs.withLock({ $0 }) == 0, Date() < end { try await Task.sleep(nanoseconds: 20_000_000) }
        _ = try await cloud.protected.ensureLease(a.manifest)
        let outcome = await update.value
        guard case .deferred = outcome else { return XCTFail("\(outcome)") }
        XCTAssertLessThan(installs.withLock { $0 }, encrypted, "the window stopped between files")
        XCTAssertNil(cloud.store.pendingRevision(.v4_0))
        XCTAssertFalse(cloud.store.trialHeld(.v4_0, build: b.build), "no hold: a take or the app's open met the window")
    }

    // MARK: a trial under way in another process

    /// A sentinel a trial of another process of the app sets now (its pid alive, its heartbeat fresh) is no death at
    /// this process's start: it is left for a later launch. Before this fix it was counted (a hold, and a second one
    /// failed the build).
    func testATrialUnderWayInAnotherProcessIsNoDeath() async throws {
        let t = UpdateTrialTests()
        let (_, b, storage, client, cloud) = try await t.installedA()
        _ = await cloud.checkForUpdate()
        client.close()
        let mark: [String: Any] = ["v4.0": ["build": b.build, "running": true, "stage": "open", "deaths": 0, "pid": Int(getppid()),
                                            "beat": Date().timeIntervalSince1970]]
        try JSONSerialization.data(withJSONObject: mark).write(to: storage.appendingPathComponent("models/trial-state.json"))
        let next = try NoWaitHarness.client(storage)
        defer { next.close() }
        let again = try XCTUnwrap(QuranLab.cloud)
        let folder = try await again.store.resolve(.v4_0, sources: [.cache], context: nil)
        XCTAssertEqual(folder.revision, "update-a")
        XCTAssertEqual(again.store.trialMark(.v4_0)?.deaths, 0, "no death counted")
        XCTAssertFalse(again.store.trialHeld(.v4_0, build: b.build))
        XCTAssertFalse(U.events.withLock { $0 }.contains("trial b"), "no second trial beside it")
    }

    // MARK: a hold read back too far ahead

    /// 44.6 item 2, as 28.11 item 3: a hold read back that ends more than 21,600 s ahead (a clock that moved back) ends
    /// at once. Before this fix the check was `now < until`, not `now < min(until, now + 21600)`: it held for the whole
    /// stored time.
    func testAHoldTooFarAheadEndsAtOnce() throws {
        let store = ModelStore(root: CloudFixtures.storage().appendingPathComponent("models"), verifier: .standard)
        try FileManager.default.createDirectory(at: store.root, withIntermediateDirectories: true)
        var m = TrialMark(build: "b")
        m.holdUntil = Date().timeIntervalSince1970 + 30 * 86_400
        store.setTrialMark(.v4_0, m)
        XCTAssertFalse(store.trialHeld(.v4_0, build: "b"))
        m.holdUntil = Date().timeIntervalSince1970 + 3600
        store.setTrialMark(.v4_0, m)
        XCTAssertTrue(store.trialHeld(.v4_0, build: "b"))
    }

    // MARK: the reference pack

    /// A Client of the NoWait build with the config naming the vectors' table as its pack.
    func packClient(_ storage: URL) async throws -> (TajweedClient, TajweedModel) {
        NoWaitHarness.setUp(connection: .unmetered)
        let table = try Data(contentsOf: try ReferenceFullTests.dir.appendingPathComponent("table.zfx"))
        let (extra, path, gz) = ReferenceFullTests.packConfig(table)
        let built = try TwoContextBuild.manifest()
        let config = CloudFixtures.config(models: ["Quran-Lab/tajweedformer-v4": built.build], extra: extra)
        let routes = CloudFixtures.server(config: config, extra: { (s: StubProtocol.Seen) -> StubProtocol.Reply? in
            if s.url.path == path {
                ReferenceFullTests.packGets.withLock { $0 += 1 }
                return StubProtocol.Reply(status: 200, headers: ["content-type": "application/gzip"], body: gz)
            }
            guard let p = TwoContextBuild.path(s) else { return nil }
            if p == ModelManifest.fileName { return StubProtocol.Reply(status: 200, headers: ["content-type": "application/json"], body: built.data) }
            guard let d = TwoContextBuild.data(p) else { return StubProtocol.Reply(status: 404) }
            return ModelDownloadTests.served(s, data: d)
        })
        StubProtocol.reset(routes)
        let client = try NoWaitHarness.client(storage)
        return (client, try await client.model())
    }

    static func stored(_ storage: URL) throws -> URL {
        let sha = ReferencePacks.sha256(try Data(contentsOf: try ReferenceFullTests.dir.appendingPathComponent("table.zfx")))
        return storage.appendingPathComponent("reference/hafs/\(sha)/expected_tj3.zfx")
    }

    /// A stored pack that cannot be read now (here its file's permissions; on an iPhone, a class the device's lock takes
    /// away) is a storage condition, never a pack the reader refused. Before this fix it was pack_mismatch, invalid.
    func testAPackThatCannotBeReadIsAStorageCondition() async throws {
        let storage = CloudFixtures.storage()
        let (client, model) = try await packClient(storage)
        defer { client.close() }
        let ref = try XCTUnwrap(model.reference)
        try await ref.fetch()
        let file = try Self.stored(storage)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path) }
        XCTAssertThrowsError(try ref.words(surah: 1, ayah: 1)) { e in
            let c = (e as? TajweedError)?.cause
            XCTAssertEqual(c?.stage, "storage", "\(String(describing: c))")
            XCTAssertNotEqual(c?.reason, "invalid")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "an unreadable pack is not deleted")
    }

    /// Contract 1.23.2's step 6: storing a pack removes the packs it supersedes (the same tokens) and the packs of tokens
    /// no build on the device names, never a pack of other tokens that a build still on the device names (the build in
    /// use's while a new build of other tokens is pending). Before this fix every other pack folder went.
    func testStoringAPackKeepsThePacksOfOtherTokens() async throws {
        let storage = CloudFixtures.storage()
        let packs = ReferencePacks(storage: storage)
        // a stored pack of other tokens: a table header naming them
        let otherSHA = String(repeating: "c", count: 64)
        let other = packs.file("hafs", otherSHA)
        try FileManager.default.createDirectory(at: other.deletingLastPathComponent(), withIntermediateDirectories: true)
        var header = Data(count: 104)
        header.replaceSubrange(72..<104, with: Data(repeating: 0xab, count: 32))
        try header.write(to: other)
        // and an older pack of the same tokens, which the new one supersedes
        let olderSHA = String(repeating: "d", count: 64)
        let older = packs.file("hafs", olderSHA)
        try FileManager.default.createDirectory(at: older.deletingLastPathComponent(), withIntermediateDirectories: true)
        var same = Data(count: 104)
        same.replaceSubrange(72..<104, with: Data(V40.hex(TwoContextBuild.tokensSHA256)))
        try same.write(to: older)
        let table = try Data(contentsOf: try ReferenceFullTests.dir.appendingPathComponent("table.zfx"))
        let (extra, _, gz) = ReferenceFullTests.packConfig(table)
        let p = try XCTUnwrap(ReferencePack(JSONValue(any: extra["reference"] as Any)))
        // and a pack of tokens no build on the device names
        let goneSHA = String(repeating: "e", count: 64)
        let gone = packs.file("hafs", goneSHA)
        try FileManager.default.createDirectory(at: gone.deletingLastPathComponent(), withIntermediateDirectories: true)
        var none = Data(count: 104)
        none.replaceSubrange(72..<104, with: Data(repeating: 0xcd, count: 32))
        try none.write(to: gone)
        try await packs.fetch(p, keepTokens: [String(repeating: "ab", count: 32), TwoContextBuild.tokensSHA256]) { () async throws(TajweedError) -> Data in gz }
        XCTAssertNotNil(packs.stored(p))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path), "the pack of a build still on the device stays")
        XCTAssertFalse(FileManager.default.fileExists(atPath: older.path), "the superseded pack goes")
        XCTAssertFalse(FileManager.default.fileExists(atPath: gone.path), "a pack no build on the device names goes")
    }

    /// A stored pack of the right size whose bytes are not the named table's is fetched again (fetch() checks its
    /// SHA-256), and then reads. Before this fix "stored" was its size only: fetch() asked nothing and words() failed
    /// for ever.
    func testAStoredPackThatDoesNotCheckIsFetchedAgain() async throws {
        let storage = CloudFixtures.storage()
        let (client, model) = try await packClient(storage)
        defer { client.close() }
        let ref = try XCTUnwrap(model.reference)
        try await ref.fetch()
        XCTAssertEqual(ReferenceFullTests.packGets.withLock { $0 }, 1)
        let file = try Self.stored(storage)
        var bytes = try Data(contentsOf: file)
        bytes[bytes.count / 2] ^= 0xff
        try bytes.write(to: file)
        try await ref.fetch()
        XCTAssertEqual(ReferenceFullTests.packGets.withLock { $0 }, 2, "fetched again")
        XCTAssertEqual(try ref.words(surah: 1, ayah: 1).count, 4)
    }

    /// 43.10: the vendored reader's functions are renamed in the SDK, so an app that links the open reader too
    /// (`zf_tajweed_reference_*`) links: no symbol of that name comes from the SDK. Before this fix the SDK exported them.
    func testTheVendoredReaderExportsNoNameOfTheOpenReader() {
        let all = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
        for f in ["zf_tajweed_reference_open", "zf_tajweed_reference_open_with", "zf_tajweed_reference_units", "zf_tajweed_reference_close",
                  "zf_tajweed_reference_ayah_json", "zf_tajweed_reference_build_begin"] {
            XCTAssertNil(dlsym(all, f), f)
        }
    }
}
#endif
