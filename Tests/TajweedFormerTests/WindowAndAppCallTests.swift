// Debug builds only: the tests stand in for the Core through StagingHooks.core, which a release build does not have.
#if DEBUG
import Foundation
import QuranLabCore
import XCTest
@testable import TajweedFormer

/// SDK 4.1.0 update windows and the app's calls during them: the app's open of a build that cannot be leased, renewals
/// during a window or a trial, packs and manifests that cannot be read now, the 30-minute floor for a window's leases,
/// and the new builds' rows. Through the Client with the Core's stand-in and the stub server, or the Core's test release
/// with its lease route's stand-in. Each test failed before its fix.
final class WindowAndAppCallTests: XCTestCase {
    typealias U = UpdateTrialTests
    typealias S = SharedCoreOpenTests

    override func tearDown() {
        NoWaitHarness.tearDown()
        U.events.withLock { $0 = [] }
        U.kept.withLock { $0 = [] }
        U.issues.withLock { $0 = [] }
        ReferenceFullTests.packGets.withLock { $0 = 0 }
    }

    // MARK: the app's open of a build that cannot be leased

    /// 44.5 item 1, 1.23.3: the app's open of a build in use that cannot be leased (its lease ended, none kept, the server
    /// refusing it) never ends the update's window, the install's only way back to a working model: the open waits for
    /// it, every file of the new build is installed, and the next model() opens the new build. Before this fix the open
    /// ended the window between files (the new build never installed) and model() failed on A's refused lease.
    func testAnOpenOfABuildThatCannotBeLeasedLetsTheWindowFinish() async throws {
        let t = UpdateTrialTests()
        let (a, b, _, client, cloud) = try await t.installedA()
        defer { client.close() }
        // A's lease ended past its grace, none kept, its last attempt refused (404 build_unknown); the server leases B
        U.kept.withLock { _ = $0.remove(a.build) }
        StagingHooks.standInLeased.withLock { _ = $0.remove(a.build) }
        StagingHooks.standInRefused.withLock { _ = $0.insert(a.build) }
        let installs = Locked(0)
        U.standIn(install: { (m: ModelManifest) throws in
            guard m.build == b.build else { return }
            installs.withLock { $0 += 1 }
            Thread.sleep(forTimeInterval: 0.3)
        }, lease: { (m: ModelManifest) throws in
            if m.build == a.build { throw RecognizerError.serverRejected(status: 404, code: "build_unknown", message: "") }
        })
        let encrypted = DownloadProfile(context: b.manifest.defaultContext, coreML: false).cpuFiles(b.manifest).filter(\.isEncrypted).count
        XCTAssertGreaterThan(encrypted, 1)
        let update = Task { await cloud.checkForUpdate() }
        let end = Date().addingTimeInterval(20)
        while installs.withLock({ $0 }) == 0, Date() < end { try await Task.sleep(nanoseconds: 20_000_000) }
        // the app's open of A, mid-window
        _ = try? await cloud.protected.ensureLease(a.manifest)
        _ = await update.value
        XCTAssertEqual(installs.withLock { $0 }, encrypted, "the window was not ended: every file of B installed")
        // and the app's model() opens B
        let model = try await client.model()
        XCTAssertEqual(model.folder.revision, "update-b")
        XCTAssertEqual(cloud.store.currentRevision(.v4_0), "update-b")
    }

    // MARK: no renewal during a window

    /// No renewal starts while a window or a trial runs, from any path: the open of the trial's model makes the window's
    /// build the folder the refresh follows (`refreshIfDue`), then the minute's tick and the network's return come.
    /// Before this fix both renewed the window's build in the background, as the build in use's.
    func testNoRenewalRunsDuringAWindow() async throws {
        let h = SharedCoreOpenTests()
        let b = try await h.build()
        let cloud = b.storage.appendingPathComponent("cloud")
        try? FileManager.default.removeItem(at: cloud.appendingPathComponent("lease-floor.json"))
        let rt = b.make()
        let coreNow = rt.status().now
        var rec = try JSONDecoder().decode(LeaseRecord.self, from: Data(contentsOf: cloud.appendingPathComponent("lease.json")))
        rec.refreshAfter = coreNow - 60
        rec.issuedAt = coreNow - 120
        try JSONEncoder().encode(rec).write(to: cloud.appendingPathComponent("lease.json"))
        XCTAssertTrue(rt.renewDue(rt.status()), "due")
        var home = b.manifest
        home.sha256 = String(repeating: "d", count: 64)
        try Self.keep(home, in: b)
        AttestPolicy.timeScale.withLock { $0 = 0 }
        defer { AttestPolicy.timeScale.withLock { $0 = 1 } }
        let from = b.transport.bodies("v1/model-key").count
        _ = try? await rt.underLease(of: b.manifest, home: home, takeWait: 0) { (_: LeaseRecord) async throws(RecognizerError) -> Bool in
            // the trial's open: the window's build is the folder the refresh follows
            rt.refreshIfDue(b.folders[0])
            rt.tick()
            rt.networkBack()
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            return true
        }
        XCTAssertEqual(S.askedBuilds(b, from: from).filter { $0 == b.manifest.build }, [], "no renewal of the window's build")
    }

    /// The build `m` keeps a lease of this install key valid for a day (its bytes do not matter to the tests).
    static func keep(_ m: ModelManifest, in b: SharedCoreOpenTests.Built) throws {
        let keptFile = b.storage.appendingPathComponent("cloud/lease-builds.json")
        var kept = (try? JSONSerialization.jsonObject(with: Data(contentsOf: keptFile)) as? [String: Any]) ?? [:]
        let now = Int(Date().timeIntervalSince1970)
        kept[m.build] = ["record": ["build": m.build, "base": "https://cdn.quranlab.ai/models/x/", "expiresAt": now + 86_400,
                                    "refreshAfter": now + 3600, "issuedAt": now - 60],
                         "lease": Data(repeating: 7, count: 64).base64URL, "install": b.key.installHash]
        try JSONSerialization.data(withJSONObject: kept).write(to: keptFile)
    }

    // MARK: a pack or manifest that cannot be read now

    /// Step 6 keeps a pack whose table cannot be read now (its tokens unknown: it may be the build in use's), and a
    /// build whose manifest cannot be read makes the tokens on the device unknown. Before this fix a read error deleted
    /// the pack, and the unreadable manifest was skipped.
    func testAPackThatCannotBeReadNowIsKeptAtAFetch() async throws {
        let storage = CloudFixtures.storage()
        let packs = ReferencePacks(storage: storage)
        let table = try Data(contentsOf: try ReferenceFullTests.dir.appendingPathComponent("table.zfx"))
        let made = ReferenceFullTests.packConfig(table)
        let p = try XCTUnwrap(ReferencePack(JSONValue(any: made.config["reference"] as Any)))
        let otherSHA = String(repeating: "c", count: 64)
        let other = packs.file("hafs", otherSHA)
        try FileManager.default.createDirectory(at: other.deletingLastPathComponent(), withIntermediateDirectories: true)
        var head = Data(count: 104)
        head.replaceSubrange(72..<104, with: Data(repeating: 0xab, count: 32))
        try head.write(to: other)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: other.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: other.path) }
        let gz = made.gz
        try await packs.fetch(p, keepTokens: []) { () async throws(TajweedError) -> Data in gz }
        XCTAssertNotNil(packs.stored(p))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path), "a pack that cannot be read now stays")
        // a manifest that cannot be read: the tokens on the device are not known
        let store = ModelStore(root: storage.appendingPathComponent("models"), verifier: .standard)
        let dir = store.root.appendingPathComponent("v4.0/rev")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let manifest = dir.appendingPathComponent(ModelManifest.fileName)
        try Data("{}".utf8).write(to: manifest)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: manifest.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: manifest.path) }
        XCTAssertNil(store.tokensOnDevice(), "not known: every pack of other tokens stays")
    }

    // MARK: the 30-minute floor for a window's leases

    /// 44.6 item 5: the 30-minute floor holds for a window's leases. The build in use, leased less than 30 minutes ago
    /// and valid in the Core, keeps no copy here: no request (the window is not now); and a window's new build with a
    /// good lease less than 30 minutes ago and nothing kept is not asked again. Before this fix both asked the server at
    /// every window.
    func testAWindowsLeasesKeepTheThirtyMinuteFloor() async throws {
        let h = SharedCoreOpenTests()
        let b = try await h.build()
        let cloud = b.storage.appendingPathComponent("cloud")
        try FileManager.default.removeItem(at: cloud.appendingPathComponent("lease-builds.json"))
        let rt = b.make()
        var other = b.manifest
        other.sha256 = String(repeating: "e", count: 64)
        var from = b.transport.bodies("v1/model-key").count
        _ = try? await rt.underLease(of: other, home: b.manifest, takeWait: 0) { (_: LeaseRecord) async throws(RecognizerError) -> Bool in true }
        XCTAssertEqual(S.askedBuilds(b, from: from), [], "the build in use within its floor: nothing asked")
        // the new build had a good lease a minute ago (its copy not kept); the build in use keeps one
        var home = b.manifest
        home.sha256 = String(repeating: "d", count: 64)
        try Self.keep(home, in: b)
        let floorFile = cloud.appendingPathComponent("lease-floor.json")
        var floor = (try? JSONSerialization.jsonObject(with: Data(contentsOf: floorFile)) as? [String: Any]) ?? [:]
        floor[other.build] = Int(Date().timeIntervalSince1970) - 60
        try JSONSerialization.data(withJSONObject: floor).write(to: floorFile)
        let rt2 = b.make()
        from = b.transport.bodies("v1/model-key").count
        _ = try? await rt2.underLease(of: other, home: home, takeWait: 0) { (_: LeaseRecord) async throws(RecognizerError) -> Bool in true }
        XCTAssertEqual(S.askedBuilds(b, from: from).filter { $0 == other.build }, [], "the new build within its floor: not asked")
    }

    // MARK: the new builds' rows

    /// A file of the new builds' rows that cannot be read now is never written over (its rows would be lost). Before
    /// this fix it was read as empty and written with the failing build's row alone.
    func testAnUnreadableRowsFileIsNotWrittenOver() async throws {
        let h = SharedCoreOpenTests()
        let b = try await h.build()
        let rt = b.make()
        let rows = b.storage.appendingPathComponent("cloud/lease-retry-new.json")
        let kept = Data(#"{"\#(String(repeating: "f", count: 64))":{"failures":2,"notBefore":1}}"#.utf8)
        try kept.write(to: rows)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: rows.path)
        var other = b.manifest
        other.sha256 = String(repeating: "e", count: 64)
        _ = try? await rt.underLease(of: other, home: b.manifest, takeWait: 0) { (_: LeaseRecord) async throws(RecognizerError) -> Bool in true }
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: rows.path)
        XCTAssertEqual(try Data(contentsOf: rows), kept, "the rows file as it was")
    }
}
#endif
