// Debug builds only: the tests stand in for the Core through StagingHooks.core, which a release build does not have.
#if DEBUG
import Foundation
import QuranLabCore
import XCTest
@testable import TajweedFormer

/// SDK 4.1.0, contract section 44 (`UPDATE_41.md`, contract release 4.1.0, 1.23.6), an update on the Client (the stub
/// server and the Core's stand-in of NoWaitTests):
/// - a new build downloads beside the build in use with no lease and no Core call (44.2 item 1); its lease and its
///   installs come in one window between takes, and the lease of the build in use goes back after it with no request,
///   only when the Core accepted the new one (44.5);
/// - a downloaded build becomes current only after its trial (44.3): at the app's open, with its lease held or kept (no
///   request), no model open and no take, the open, one warm chunk and the close, then the switch;
/// - only the build's own files after a fresh install, or a second death with the sentinel set, fail it (reported once
///   as `update_failed`, `trial:<stage>:<code>`); everything else is not now, a hold of 6 hours after its lease (44.4).
final class UpdateTrialTests: XCTestCase {
    typealias Build = (data: Data, build: String, manifest: ModelManifest)

    /// What the Core's stand-in and the server saw, in order: `lease <revision>` (a lease asked of the server),
    /// `restore <revision>` (a kept lease put back with no request), `install <revision> <path>`, `trial <revision>`,
    /// `get <revision> <path>`.
    static let events = Locked<[String]>([])
    /// The revision of each build id the tests serve.
    static let names = Locked<[String: String]>([:])
    /// The builds whose lease the stand-in gave: kept on the device, put back with no request.
    static let kept = Locked<Set<String>>([])
    /// The issues the updater sent (kind, code, revision).
    static let issues = Locked<[String]>([])

    static func name(_ build: String) -> String { names.withLock { $0[build] } ?? build }

    override func tearDown() {
        NoWaitHarness.tearDown()
        Self.events.withLock { $0 = [] }
        Self.kept.withLock { $0 = [] }
        Self.issues.withLock { $0 = [] }
    }

    /// The stand-in: NoWaitHarness's lease and install, each noted; `lease` refuses a build's lease (its lease asked of
    /// the server); `open`, the build whose model is open on the Core; `trial`, the trial open's answer.
    static func standIn(open: @escaping @Sendable () -> ModelManifest? = { nil },
                        trial: @escaping @Sendable (ModelFolder) throws -> Void = { _ in },
                        install refuse: @escaping @Sendable (ModelManifest) throws -> Void = { _ in },
                        lease refuseLease: @escaping @Sendable (ModelManifest) throws -> Void = { _ in }) {
        var core = NoWaitHarness.core()
        let lease = core.lease, install = core.install
        core.lease = { (m: ModelManifest) async throws -> LeaseRecord in
            events.withLock { $0.append("lease \(name(m.build))") }
            try refuseLease(m)
            kept.withLock { _ = $0.insert(m.build) }
            return try await lease(m)
        }
        core.kept = { (m: ModelManifest) -> Bool in kept.withLock { $0.contains(m.build) } }
        core.restore = { (m: ModelManifest) -> Bool in
            guard kept.withLock({ $0.contains(m.build) }) else { return false }
            events.withLock { $0.append("restore \(name(m.build))") }
            return true
        }
        core.install = { (m: ModelManifest, path: String, folder: URL) throws in
            try refuse(m)
            try install(m, path, folder)
            events.withLock { $0.append("install \(name(m.build)) \(path)") }
        }
        core.trialOpen = { (f: ModelFolder) throws in
            events.withLock { $0.append("trial \(name(f.manifest.build))") }
            try trial(f)
        }
        core.openManifest = open
        StagingHooks.core.withLock { $0 = core }
    }

    /// The server: the config naming `target`, and each build's manifest and files by its own folder (`down`: the files
    /// of that build answer 503).
    static func serve(target: Build, builds: [Build], down: String? = nil, wrong: String? = nil) {
        let config = CloudFixtures.config(models: ["Quran-Lab/tajweedformer-v4": target.build])
        let routes = CloudFixtures.server(config: config, extra: { (s: StubProtocol.Seen) -> StubProtocol.Reply? in
            guard let p = TwoContextBuild.path(s) else { return nil }
            guard let b = builds.first(where: { s.url.path.contains($0.build) }) else { return StubProtocol.Reply(status: 404) }
            if p == ModelManifest.fileName { return StubProtocol.Reply(status: 200, headers: ["content-type": "application/json"], body: b.data) }
            guard var d = TwoContextBuild.data(p) else { return StubProtocol.Reply(status: 404) }
            events.withLock { $0.append("get \(name(b.build)) \(p)") }
            if b.build == down { return StubProtocol.Reply(status: 503) }
            if b.build == wrong { d[d.startIndex] ^= 0xff }
            return ModelDownloadTests.served(s, data: d)
        })
        StubProtocol.reset(routes)
    }

    /// Build A installed and current (a first install through `prefetch`), the config then naming B; the Client, its
    /// updater's issues noted.
    func installedA() async throws -> (a: Build, b: Build, storage: URL, client: TajweedClient, cloud: QuranLabCloud) {
        NoWaitHarness.setUp(connection: .unmetered)
        let a = try TwoContextBuild.manifest(revision: "update-a"), b = try TwoContextBuild.manifest(revision: "update-b")
        Self.names.withLock { $0[a.build] = "a"; $0[b.build] = "b" }
        Self.standIn()
        Self.serve(target: a, builds: [a, b])
        let storage = CloudFixtures.storage()
        let client = try NoWaitHarness.client(storage)
        try await client.prefetch()
        let cloud = try XCTUnwrap(QuranLab.cloud)
        Self.noteIssues(cloud)
        XCTAssertEqual(cloud.store.currentRevision(.v4_0), "update-a")
        Self.events.withLock { $0 = [] }
        Self.serve(target: b, builds: [a, b])
        _ = await cloud.refreshConfig()
        XCTAssertEqual(cloud.targetRevision(.v4_0), b.build)
        return (a, b, storage, client, cloud)
    }

    static func noteIssues(_ cloud: QuranLabCloud) {
        cloud.updater.issue.withLock {
            $0 = { (kind: String, code: String, revision: String?) in issues.withLock { $0.append("\(kind) \(code) \(revision ?? "")") } }
        }
    }

    static func leases(_ ev: [String]) -> [String] { ev.filter { $0.hasPrefix("lease") || $0.hasPrefix("restore") || $0.hasPrefix("trial") } }

    /// 44.11 item 1, the iOS case: with A's model open, B's files download with no lease and no Core call; then one
    /// window between takes: B's lease, the installs, and A's kept lease back with no request. No trial yet (B stays
    /// pending), and A stays current.
    func testAnUpdateDownloadsWithNoLeaseAndInstallsInOneWindow() async throws {
        let (a, _, _, client, cloud) = try await installedA()
        defer { client.close() }
        Self.standIn(open: { a.manifest })
        let outcome = await cloud.checkForUpdate()
        guard case .pending = outcome else { return XCTFail("\(outcome)") }
        let ev = Self.events.withLock { $0 }
        XCTAssertEqual(Self.leases(ev), ["lease b", "restore a"], "\(ev)")
        let lastGet = try XCTUnwrap(ev.lastIndex { $0.hasPrefix("get b") })
        let lease = try XCTUnwrap(ev.firstIndex(of: "lease b"))
        XCTAssertLessThan(lastGet, lease, "B's files are all on disk before its lease: \(ev)")
        XCTAssertTrue(ev.indices.filter { ev[$0].hasPrefix("install b") }.allSatisfy { $0 > lease && $0 < ev.firstIndex(of: "restore a")! }, "\(ev)")
        XCTAssertEqual(cloud.store.currentRevision(.v4_0), "update-a")
        XCTAssertEqual(cloud.store.pendingRevision(.v4_0), "update-b")
    }

    /// 44.5: with no model open the current build's kept lease is put back after the window all the same, with no
    /// request.
    func testTheCurrentBuildsLeaseIsPutBackWithNoModelOpen() async throws {
        let (_, _, _, client, cloud) = try await installedA()
        defer { client.close() }
        let outcome = await cloud.checkForUpdate()
        guard case .pending = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(Self.leases(Self.events.withLock { $0 }), ["lease b", "restore a"])
    }

    /// 44.5 item 4 and 44.11 item 5: the new build's lease refused (403, 404 build_unknown, 503): nothing is put back (the
    /// Core still holds A's lease, and an accept would clear its marks), no report, no failed download, no hold; the build's
    /// files stay owed.
    func testARefusedLeaseOfTheNewBuildPutsNothingBackAndCostsNothing() async throws {
        let (_, b, _, client, cloud) = try await installedA()
        defer { client.close() }
        for (status, code) in [(403, "lease_attestation_required"), (404, "build_unknown"), (503, "lease_unavailable")] {
            Self.events.withLock { $0 = [] }
            Self.standIn(lease: { (m: ModelManifest) throws in
                if m.build == b.build { throw RecognizerError.serverRejected(status: status, code: code, message: "") }
            })
            let outcome = await cloud.checkForUpdate()
            guard case .deferred = outcome else { return XCTFail("\(code): \(outcome)") }
            XCTAssertEqual(Self.leases(Self.events.withLock { $0 }), ["lease b"], code)
            XCTAssertFalse(cloud.store.trialHeld(.v4_0, build: b.build), "\(code): no hold before the lease")
        }
        let failed = cloud.analytics.pending.flatMap { $0.downloads.filter { $0.key.contains(b.build) }.map(\.value.failed) }.reduce(0, +)
        XCTAssertEqual(failed, 0, "no failed download counted")
        XCTAssertEqual(Self.issues.withLock { $0 }, [], "no report")
        XCTAssertNil(cloud.store.pendingRevision(.v4_0))
        XCTAssertEqual(cloud.store.currentRevision(.v4_0), "update-a")
    }

    /// An install window that throws (no room) puts the current build's lease back; nothing is pending, and the build is
    /// held (a not-now after its lease, 44.6 item 2).
    func testAFailedInstallWindowPutsTheCurrentBuildsLeaseBack() async throws {
        let (_, b, _, client, cloud) = try await installedA()
        defer { client.close() }
        Self.standIn(install: { (m: ModelManifest) throws in
            if m.build == b.build { throw RecognizerError.insufficientStorage(needed: 1 << 30, available: 1 << 20) }
        })
        _ = await cloud.checkForUpdate()
        XCTAssertEqual(Self.leases(Self.events.withLock { $0 }), ["lease b", "restore a"])
        XCTAssertNil(cloud.store.pendingRevision(.v4_0))
        XCTAssertEqual(cloud.store.currentRevision(.v4_0), "update-a")
        XCTAssertTrue(cloud.store.trialHeld(.v4_0, build: b.build))
        XCTAssertEqual(Self.issues.withLock { $0 }, [])
    }

    /// An install the Core refuses for another build's lease is not now, never a failed download.
    func testAnInstallRefusedForAnotherBuildsLeaseIsNoFailedDownload() async throws {
        let (_, b, _, client, cloud) = try await installedA()
        defer { client.close() }
        Self.standIn(install: { (m: ModelManifest) throws in
            if m.build == b.build { throw OtherBuildLeaseTests.otherBuilds }
        })
        let outcome = await cloud.checkForUpdate()
        guard case .deferred = outcome else { return XCTFail("\(outcome)") }
        let failed = cloud.analytics.pending.flatMap { $0.downloads.filter { $0.key.contains(b.build) }.map(\.value.failed) }.reduce(0, +)
        XCTAssertEqual(failed, 0, "no failed download counted")
    }

    /// 44.4, Not now: a failure of the new build's download itself is a failed download attempt in the counts, as any
    /// download's, and not now for the build (no report); a file whose SHA-256 is not the manifest's still sends its
    /// security signal (`checksum_mismatch`).
    func testAFailedFetchOfTheNewBuildIsAFailedDownloadAndNotNow() async throws {
        let (a, b, _, client, cloud) = try await installedA()
        defer { client.close() }
        Self.serve(target: b, builds: [a, b], down: b.build)
        let outcome = await cloud.checkForUpdate()
        guard case .deferred = outcome else { return XCTFail("\(outcome)") }
        let failed = cloud.analytics.pending.flatMap { $0.downloads.filter { $0.key.contains(b.build) }.map(\.value.failed) }.reduce(0, +)
        XCTAssertEqual(failed, 1, "a failed download attempt")
        XCTAssertEqual(Self.issues.withLock { $0 }, [], "no report, no signal for a 503")
        XCTAssertFalse(Self.events.withLock { $0 }.contains("lease b"), "no lease for a download")
        Self.serve(target: b, builds: [a, b], wrong: b.build)
        _ = await cloud.checkForUpdate()
        let signals = Self.issues.withLock { $0 }
        XCTAssertFalse(signals.isEmpty)
        XCTAssertTrue(signals.allSatisfy { $0.hasPrefix("checksum_mismatch checksum_mismatch ") }, "\(signals)")
    }

    /// 38.6: a lease answer that names another folder than the one the files came from: those files go, and the build's
    /// files come from the folder it names (its owed record keeps it).
    func testALeaseThatNamesAnotherFolderTakesTheFilesFromThere() async throws {
        let (_, b, _, client, cloud) = try await installedA()
        defer { client.close() }
        var core = try XCTUnwrap(StagingHooks.core.withLock { $0 })
        let lease = core.lease
        core.lease = { (m: ModelManifest) async throws -> LeaseRecord in
            var r = try await lease(m)
            if m.build == b.build { r.base = "https://cdn.quranlab.ai/models/Quran-Lab/tajweedformer-v4/\(m.build)-moved/sdk/v4.0/" }
            return r
        }
        StagingHooks.core.withLock { $0 = core }
        let outcome = await cloud.checkForUpdate()
        guard case .pending = outcome else { return XCTFail("\(outcome)") }
        let ev = Self.events.withLock { $0 }
        XCTAssertEqual(Self.leases(ev), ["lease b", "restore a", "lease b", "restore a"], "\(ev)")
        let gets = ev.filter { $0.hasPrefix("get b") }
        XCTAssertEqual(gets.count, 2 * Set(gets).count, "every file fetched again from the folder the answer named: \(ev)")
    }

    /// 44.3: the pending build becomes current at the app's next open after its trial: its kept lease put back with no
    /// request, the open, the warm chunk and the close, then the switch, the new build's lease kept.
    func testAPendingBuildBecomesCurrentAfterItsTrialOpen() async throws {
        let (_, _, storage, client, cloud) = try await installedA()
        defer { client.close() }
        _ = await cloud.checkForUpdate()
        Self.events.withLock { $0 = [] }
        let folder = try await cloud.store.resolve(.v4_0, sources: [.cache], context: nil)
        XCTAssertEqual(folder.revision, "update-b")
        XCTAssertEqual(Self.events.withLock { $0 }, ["restore b", "trial b"])
        XCTAssertEqual(cloud.store.currentRevision(.v4_0), "update-b")
        XCTAssertEqual(cloud.store.previousRevision(.v4_0), "update-a")
        XCTAssertNil(cloud.store.trialMark(.v4_0), "no sentinel left")
        XCTAssertFalse(FileManager.default.fileExists(atPath: storage.appendingPathComponent("cloud/lease-window.json").path))
    }

    /// 44.3: at the app's open a trial makes no request. With no lease of the new build to be had with none, the build in
    /// use opens, and the new build's lease is asked in the background between takes; the next open tries it.
    func testAtTheAppsOpenATrialMakesNoRequest() async throws {
        let (_, b, _, client, cloud) = try await installedA()
        defer { client.close() }
        _ = await cloud.checkForUpdate()
        Self.kept.withLock { _ = $0.remove(b.build) }
        Self.events.withLock { $0 = [] }
        let first = try await cloud.store.resolve(.v4_0, sources: [.cache], context: nil)
        XCTAssertEqual(first.revision, "update-a", "the build in use opens")
        XCTAssertFalse(Self.events.withLock { $0 }.contains("trial b"))
        // the lease asked in the background, and A's put back
        let end = Date().addingTimeInterval(10)
        while Self.events.withLock({ $0 }).last != "restore a", Date() < end { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(Self.leases(Self.events.withLock { $0 }), ["lease b", "restore a"])
        Self.events.withLock { $0 = [] }
        let next = try await cloud.store.resolve(.v4_0, sources: [.cache], context: nil)
        XCTAssertEqual(next.revision, "update-b")
        XCTAssertEqual(Self.events.withLock { $0 }, ["restore b", "trial b"], "no request at this open either")
    }

    /// Contract 44.5 item 1 (1.23.3): a build in use that cannot be leased (its lease ended past any grace, none kept, and
    /// the server refuses it: a build it no longer leases, 404 build_unknown) does not strand the install. The server
    /// leases the new build: its window runs with nothing of A to keep or put back (A's lease asked once, never again,
    /// never waited on), B's files are installed, and at the app's next open B's trial passes and B becomes current. With
    /// only the rule that a window starts with a kept lease of the build in use, every window waited for a kept lease of
    /// A that never came.
    func testABuildInUseThatCannotBeLeasedDoesNotStrandTheUpdate() async throws {
        let (a, b, storage, client, cloud) = try await installedA()
        defer { client.close() }
        // A's lease has ended past its grace: none kept, none in force
        Self.kept.withLock { _ = $0.remove(a.build) }
        StagingHooks.standInLeased.withLock { _ = $0.remove(a.build) }
        Self.standIn(lease: { (m: ModelManifest) throws in
            if m.build == a.build { throw RecognizerError.serverRejected(status: 404, code: "build_unknown", message: "") }
        })
        Self.events.withLock { $0 = [] }
        _ = await cloud.checkForUpdate()
        let ev = Self.events.withLock { $0 }
        XCTAssertEqual(Self.leases(ev).filter { !$0.hasPrefix("trial") }, ["lease a", "lease b"], "A asked once, refused; then B's lease: \(ev)")
        XCTAssertFalse(ev.contains("restore a"), "nothing of A to put back")
        XCTAssertTrue(ev.contains { $0.hasPrefix("install b ") }, "B's files installed in its window")
        XCTAssertFalse(FileManager.default.fileExists(atPath: storage.appendingPathComponent("cloud/lease-window.json").path))
        // the app's next open: B's trial with its kept lease (no request), and the switch
        Self.events.withLock { $0 = [] }
        if cloud.store.currentRevision(.v4_0) != "update-b" {
            let folder = try await cloud.store.resolve(.v4_0, sources: [.cache], context: nil)
            XCTAssertEqual(folder.revision, "update-b")
            XCTAssertFalse(Self.events.withLock { $0 }.contains("lease a"), "A's lease never asked again")
        }
        XCTAssertEqual(cloud.store.currentRevision(.v4_0), "update-b", "the passed trial made B current")
        XCTAssertNil(cloud.store.pendingRevision(.v4_0))
        XCTAssertEqual(Self.issues.withLock { $0 }, [], "no report")
    }

    /// 44.3: the trial's open runs only with no model open in the Core; the build in use's model is never closed for it.
    func testATrialWaitsWhileAModelIsOpen() async throws {
        let (a, _, _, client, cloud) = try await installedA()
        defer { client.close() }
        _ = await cloud.checkForUpdate()
        Self.standIn(open: { a.manifest })
        Self.kept.withLock { $0 = Set(Self.names.withLock { $0.keys }) }
        Self.events.withLock { $0 = [] }
        let folder = try await cloud.store.resolve(.v4_0, sources: [.cache], context: nil)
        XCTAssertEqual(folder.revision, "update-a")
        XCTAssertEqual(Self.events.withLock { $0 }, [], "nothing leased, opened or closed")
        XCTAssertEqual(cloud.store.pendingRevision(.v4_0), "update-b")
        XCTAssertFalse(cloud.store.trialHeld(.v4_0, build: try XCTUnwrap(cloud.targetRevision(.v4_0))))
    }

    /// A trial that is not now after its lease (here: the open answers needs_connection) leaves the build pending and
    /// the build in use current, held 6 hours (44.6 item 2); taken once the hold is over.
    func testATrialOpenNotNowKeepsThePendingBuild() async throws {
        let (_, b, _, client, cloud) = try await installedA()
        defer { client.close() }
        _ = await cloud.checkForUpdate()
        Self.standIn(trial: { _ in throw RecognizerError.offline("needs_connection: no valid lease for this model on the device") })
        Self.kept.withLock { $0 = Set(Self.names.withLock { $0.keys }) }
        let folder = try await cloud.store.resolve(.v4_0, sources: [.cache], context: nil)
        XCTAssertEqual(folder.revision, "update-a", "the build in use serves")
        XCTAssertEqual(cloud.store.pendingRevision(.v4_0), "update-b")
        XCTAssertNil(cloud.store.trialFailed(.v4_0))
        XCTAssertTrue(cloud.store.trialHeld(.v4_0, build: b.build))
        XCTAssertTrue(Self.events.withLock { $0 }.contains("restore a"), "the build in use's lease went back")
        Self.standIn()
        Self.kept.withLock { $0 = Set(Self.names.withLock { $0.keys }) }
        Self.events.withLock { $0 = [] }
        let held = try await cloud.store.resolve(.v4_0, sources: [.cache], context: nil)
        XCTAssertEqual(held.revision, "update-a", "held after a not now")
        XCTAssertEqual(Self.events.withLock { $0 }, [], "held: nothing leased or opened")
        cloud.store.setTrialMark(.v4_0, nil)
        let again = try await cloud.store.resolve(.v4_0, sources: [.cache], context: nil)
        XCTAssertEqual(again.revision, "update-b", "taken once the hold is over")
    }

    /// Contract 44.7 item 0 (1.23.5): a trial that the app's own call ends (an open, a warm or context change, a take's
    /// start: each asks the window to end first) is not now with no hold, as for a take: here the app's call asks the
    /// window to end while the trial's model is open, and the trial's model is closed under it. The same close with no
    /// ask of the app (the Client's close, removeModels(): vector warm_closed_under_trial) keeps its hold. Before this
    /// fix both held the build 6 hours.
    func testATrialTheAppsOwnCallEndsIsNotNowWithNoHold() async throws {
        let (a, b, storage, client, cloud) = try await installedA()
        defer { client.close() }
        _ = await cloud.checkForUpdate()
        let window = LeaseWindows.of(storage)
        Self.standIn(trial: { (_: ModelFolder) throws in
            window.askStopNow(otherThan: a.build)
            throw CoreStream.closed
        })
        Self.kept.withLock { $0 = Set(Self.names.withLock { $0.keys }) }
        let folder = try await cloud.store.resolve(.v4_0, sources: [.cache], context: nil)
        XCTAssertEqual(folder.revision, "update-a", "the build in use serves")
        XCTAssertEqual(cloud.store.pendingRevision(.v4_0), "update-b")
        XCTAssertFalse(cloud.store.trialHeld(.v4_0, build: b.build), "the app's own call: no hold")
        XCTAssertEqual(Self.issues.withLock { $0 }, [], "no report")
        // the model closed under the trial with no ask of the app: held
        Self.standIn(trial: { (_: ModelFolder) throws in throw CoreStream.closed })
        Self.kept.withLock { $0 = Set(Self.names.withLock { $0.keys }) }
        _ = try await cloud.store.resolve(.v4_0, sources: [.cache], context: nil)
        XCTAssertTrue(cloud.store.trialHeld(.v4_0, build: b.build), "closed under the trial by the Client: held")
    }

    /// 44.4 and 44.11 item 6: the build's own device form refused after the trial installed it (QLC_E_FILE, detail 14):
    /// failed. The build in use stays current, the pending build and its folder go, one report `trial:open:file:14` with
    /// the build's version, the record, and no download of it until the config names another build.
    func testABuildThatFailsItsTrialIsNotTakenNorDownloadedAgain() async throws {
        let (a, b, storage, client, cloud) = try await installedA()
        defer { client.close() }
        _ = await cloud.checkForUpdate()
        let file14 = CoreFailure(status: QLC_E_FILE, detail: QLC_D_FILE_TAG, call: "qlc_model_open").recognizerError
        Self.standIn(trial: { _ in throw file14 })
        Self.kept.withLock { $0 = Set(Self.names.withLock { $0.keys }) }
        let folder = try await cloud.store.resolve(.v4_0, sources: [.cache], context: nil)
        XCTAssertEqual(folder.revision, "update-a")
        XCTAssertEqual(cloud.store.currentRevision(.v4_0), "update-a")
        XCTAssertNil(cloud.store.pendingRevision(.v4_0))
        XCTAssertFalse(FileManager.default.fileExists(atPath: storage.appendingPathComponent("models/v4.0/update-b").path))
        XCTAssertEqual(cloud.store.trialFailed(.v4_0), b.build, "recorded")
        XCTAssertEqual(cloud.store.failedBuild(.v4_0)?.code, "trial:open:file:14")
        XCTAssertEqual(Self.issues.withLock { $0 }, ["update_failed trial:open:file:14 \(b.manifest.version)"])
        Self.events.withLock { $0 = [] }
        let outcome = await cloud.checkForUpdate()
        guard case .deferred = outcome else { return XCTFail("\(outcome)") }
        XCTAssertFalse(Self.events.withLock { $0 }.contains { $0.hasPrefix("get b") || $0 == "lease b" }, "not downloaded again")
        XCTAssertEqual(Self.issues.withLock { $0 }.count, 1, "reported once")
        // the config names another build: the record ends and that build downloads
        let c = try TwoContextBuild.manifest(revision: "update-c")
        Self.names.withLock { $0[c.build] = "c" }
        Self.standIn()
        Self.serve(target: c, builds: [a, b, c])
        _ = await cloud.refreshConfig()
        let next = await cloud.checkForUpdate()
        guard case .pending = next else { return XCTFail("\(next)") }
        XCTAssertNil(cloud.store.trialFailed(.v4_0))
    }

    /// 44.4 and 44.11 item 6: the same refusal on device forms an earlier process left (not fresh) is not now: no report,
    /// no record, those forms go (here with the pending folder: the next update downloads and installs them fresh), a hold.
    func testARefusalOfFormsThatAreNotFreshIsNotNow() async throws {
        let (_, b, _, client, cloud) = try await installedA()
        defer { client.close() }
        _ = await cloud.checkForUpdate()
        FreshForms.ended(b.build)
        let file14 = CoreFailure(status: QLC_E_FILE, detail: QLC_D_FILE_TAG, call: "qlc_model_open").recognizerError
        Self.standIn(trial: { _ in throw file14 })
        Self.kept.withLock { $0 = Set(Self.names.withLock { $0.keys }) }
        let folder = try await cloud.store.resolve(.v4_0, sources: [.cache], context: nil)
        XCTAssertEqual(folder.revision, "update-a")
        XCTAssertNil(cloud.store.trialFailed(.v4_0), "not failed")
        XCTAssertEqual(Self.issues.withLock { $0 }, [], "no report")
        XCTAssertNil(cloud.store.pendingRevision(.v4_0), "its forms went")
        XCTAssertTrue(cloud.store.trialHeld(.v4_0, build: b.build))
    }

    /// An update that becomes current at once (`activate`) is tried in its window (with no model open): one that does not
    /// open is failed (its own manifest refused after its fresh install), A stays current and its lease goes back; one
    /// that opens becomes current and keeps its lease.
    func testAnUpdateThatBecomesCurrentAtOnceIsTriedInItsWindow() async throws {
        let (_, b, _, client, cloud) = try await installedA()
        defer { client.close() }
        Self.standIn(trial: { _ in throw RecognizerError.manifestInvalid("the Core refused the manifest (qlc_model_open, detail 1)") })
        let failed = await cloud.updater.update(.v4_0, to: b.build, activate: true)
        guard case .failed = failed else { return XCTFail("\(failed)") }
        XCTAssertEqual(Self.leases(Self.events.withLock { $0 }), ["lease b", "trial b", "restore a"])
        XCTAssertEqual(cloud.store.currentRevision(.v4_0), "update-a")
        XCTAssertEqual(cloud.store.trialFailed(.v4_0), b.build)
        XCTAssertEqual(Self.issues.withLock { $0 }, ["update_failed trial:open:manifest:1 \(b.manifest.version)"])
        Self.events.withLock { $0 = [] }
        cloud.store.setTrialFailed(.v4_0, build: nil)
        Self.standIn()
        let passed = await cloud.updater.update(.v4_0, to: b.build, activate: true)
        guard case .installed(let m, _) = passed else { return XCTFail("\(passed)") }
        XCTAssertEqual(m.revision, "update-b")
        XCTAssertEqual(cloud.store.currentRevision(.v4_0), "update-b")
        XCTAssertEqual(Self.leases(Self.events.withLock { $0 }), ["lease b", "trial b"], "it became current: nothing put back")
    }

    /// A trial that was not now after the build's lease is held for hours: the next loads do not try it again.
    func testANotNowTrialIsHeldForHours() async throws {
        let (_, _, _, client, cloud) = try await installedA()
        defer { client.close() }
        _ = await cloud.checkForUpdate()
        Self.standIn(trial: { _ in throw RecognizerError.engineFailed(code: Int(QLC_E_NOMEM), message: "not enough memory (qlc_model_open)") })
        Self.kept.withLock { $0 = Set(Self.names.withLock { $0.keys }) }
        Self.events.withLock { $0 = [] }
        _ = try await cloud.store.resolve(.v4_0, sources: [.cache], context: nil)
        XCTAssertTrue(Self.events.withLock { $0 }.contains("trial b"))
        Self.events.withLock { $0 = [] }
        let again = try await cloud.store.resolve(.v4_0, sources: [.cache], context: nil)
        XCTAssertEqual(again.revision, "update-a")
        XCTAssertEqual(Self.events.withLock { $0 }, [], "held: nothing asked or opened")
        XCTAssertEqual(cloud.store.pendingRevision(.v4_0), "update-b", "still pending")
        // a hold read back that ends more than 6 hours ahead (a clock that moved back) ends at once (44.6 item 2)
        var mark = try XCTUnwrap(cloud.store.trialMark(.v4_0))
        mark.holdUntil = Date().timeIntervalSince1970 + 30 * 86_400
        cloud.store.setTrialMark(.v4_0, mark)
        XCTAssertFalse(cloud.store.trialHeld(.v4_0, build: mark.build))
    }

    /// 44.4, Failed item 1, and 44.11 item 4: the process died with the sentinel set in the trial's open: the next start
    /// counts one death (not now, a hold, no report); died again: failed, one report `trial:open:crash`, the record, and
    /// the pending build gone.
    func testATrialThatDiedTwiceMarksTheBuildFailed() async throws {
        let (_, b, storage, client, cloud) = try await installedA()
        _ = await cloud.checkForUpdate()
        client.close()
        // the first death
        cloud.store.setTrialMark(.v4_0, { var m = TrialMark(build: b.build); m.running = true; m.stage = "open"; return m }())
        let second = try NoWaitHarness.client(storage)
        let again = try XCTUnwrap(QuranLab.cloud)
        Self.noteIssues(again)
        Self.events.withLock { $0 = [] }
        let folder = try await again.store.resolve(.v4_0, sources: [.cache], context: nil)
        XCTAssertEqual(folder.revision, "update-a")
        XCTAssertFalse(Self.events.withLock { $0 }.contains("trial b"), "held after the first death")
        XCTAssertEqual(again.store.trialMark(.v4_0)?.deaths, 1)
        XCTAssertTrue(again.store.trialHeld(.v4_0, build: b.build))
        XCTAssertNil(again.store.trialFailed(.v4_0))
        XCTAssertEqual(Self.issues.withLock { $0 }, [])
        second.close()
        // the second death, in the warm chunk
        var m = try XCTUnwrap(again.store.trialMark(.v4_0))
        m.running = true
        m.stage = "warm"
        again.store.setTrialMark(.v4_0, m)
        let third = try NoWaitHarness.client(storage)
        defer { third.close() }
        let last = try XCTUnwrap(QuranLab.cloud)
        Self.noteIssues(last)
        let after = try await last.store.resolve(.v4_0, sources: [.cache], context: nil)
        XCTAssertEqual(after.revision, "update-a")
        XCTAssertNil(last.store.pendingRevision(.v4_0))
        XCTAssertEqual(last.store.trialFailed(.v4_0), b.build)
        XCTAssertEqual(Self.issues.withLock { $0 }, ["update_failed trial:warm:crash \(b.manifest.version)"])
    }

    /// A pending folder that cannot be read now (here its manifest is not there: `ModelFolder.open` says model_missing
    /// for any read that fails) stays pending.
    func testAPendingFolderThatCannotBeReadStaysPending() async throws {
        let (_, _, storage, client, cloud) = try await installedA()
        defer { client.close() }
        _ = await cloud.checkForUpdate()
        try FileManager.default.removeItem(at: storage.appendingPathComponent("models/v4.0/update-b/manifest.json"))
        let folder = try await cloud.store.resolve(.v4_0, sources: [.cache], context: nil)
        XCTAssertEqual(folder.revision, "update-a")
        XCTAssertEqual(cloud.store.pendingRevision(.v4_0), "update-b", "not dropped")
        XCTAssertNil(cloud.store.trialFailed(.v4_0))
    }

    /// 44.2 item 4: the failed-build record never blocks a first install of the same build.
    func testATrialFailedRecordDoesNotBlockAFirstInstall() async throws {
        NoWaitHarness.setUp(connection: .unmetered)
        let a = try TwoContextBuild.manifest(revision: "update-a")
        Self.names.withLock { $0[a.build] = "a" }
        Self.standIn()
        Self.serve(target: a, builds: [a])
        let storage = CloudFixtures.storage()
        let client = try NoWaitHarness.client(storage)
        defer { client.close() }
        let cloud = try XCTUnwrap(QuranLab.cloud)
        cloud.store.setTrialFailed(.v4_0, build: a.build)
        try await client.prefetch()
        XCTAssertEqual(cloud.store.currentRevision(.v4_0), "update-a")
    }

    /// 44.4: with no runtime to open it, a trial is not now, never passed.
    func testATrialWithNoRuntimeIsNotNow() async throws {
        let store = ModelStore(root: CloudFixtures.storage().appendingPathComponent("models"), verifier: .standard)
        let u = ModelUpdater(store: store, client: { nil }, protected: { nil })
        let folder = try ModelOpenReportTests.testFolder()
        let d = await u.trialPending(folder, id: .v4_0, build: "b", context: "c16_l64", home: nil, commit: { true })
        XCTAssertEqual(d.outcome, .notNow)
        XCTAssertEqual(d.holdSeconds, 0)
    }

    /// A process ended in the middle of an update (its files on disk, none installed, nothing put in place) leaves the
    /// build in use current; the next start's resume installs and stages the update from the bytes on disk.
    func testAKillMidUpdateLeavesTheOldBuildWorking() async throws {
        let (_, b, storage, client, cloud) = try await installedA()
        // the update's files on disk, held for the installs, and the process ends in its window (the new build's lease
        // under way)
        var core = try XCTUnwrap(StagingHooks.core.withLock { $0 })
        let lease = core.lease
        core.lease = { (m: ModelManifest) async throws -> LeaseRecord in
            guard m.build == b.build else { return try await lease(m) }
            Self.events.withLock { $0.append("lease b") }
            while !Task.isCancelled { try await Task.sleep(nanoseconds: 20_000_000) }
            throw CancellationError()
        }
        StagingHooks.core.withLock { $0 = core }
        let call = Task { await cloud.updater.update(.v4_0, to: b.build, activate: false, by: "sdk") }
        let end = Date().addingTimeInterval(20)
        while !Self.events.withLock({ $0 }).contains("lease b"), Date() < end { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(Self.events.withLock { $0 }.contains { $0.hasPrefix("get b") }, "the files came first")
        call.cancel()
        _ = await call.value
        client.close()
        XCTAssertEqual(cloud.store.currentRevision(.v4_0), "update-a", "the build in use stays current")
        XCTAssertNil(cloud.store.pendingRevision(.v4_0))
        Self.standIn()
        let next = try NoWaitHarness.client(storage)
        defer { next.close() }
        let again = try XCTUnwrap(QuranLab.cloud)
        let folder = try await again.store.resolve(.v4_0, sources: [.cache], context: nil)
        XCTAssertEqual(folder.revision, "update-a", "and is the one opened")
        await again.resumeOwed()
        _ = await again.checkForUpdate()
        XCTAssertEqual(again.store.pendingRevision(.v4_0), "update-b")
    }
}
#endif
