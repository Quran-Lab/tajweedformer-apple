import Foundation
import XCTest
@testable import TajweedFormer

/// SDK 4.1.1, contract section 50 (`KEY_BUILDS_50.md`, contract commit b42ebe18, 1.34.0): the vectors `key_id`, `token`,
/// `stored`, `in_use` and `prune_keeps` of `vectors/key_builds_50.json` (copied into Fixtures/vectors40, SOURCE.txt)
/// through the SDK's own code (50.6 item 3). Each test fails when it reads fewer cases than the file holds. `lease` is
/// qlab-api's (50.3).
final class KeyBuilds50VectorTests: XCTestCase {
    static func cases(_ name: String, _ count: Int) throws -> [[String: Any]] {
        let v = try V40.json("key_builds_50.json")
        XCTAssertEqual(v["version"] as? String, "1.34.0")
        let c = try XCTUnwrap(v[name] as? [[String: Any]], name)
        XCTAssertEqual(c.count, count, "every case of \(name) is read")
        return c
    }

    /// A developer key whose id is `id` (the vectors' signature is made up), or for nil one with no id of 50.1's form.
    static func key(_ id: String?) -> String { "qlk_v1_\(id ?? "local_test")_AbCdEfGhIjKlMnOpQrStUv" }

    static func write(_ value: String, _ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(value.utf8).write(to: url)
    }

    override func tearDown() {
        StubProtocol.reset { _ in .down }
        super.tearDown()
    }

    func testKeyID() throws {
        for c in try Self.cases("key_id", 12) {
            let name = try XCTUnwrap(c["name"] as? String)
            let key = try XCTUnwrap(c["key"] as? String, name)
            XCTAssertEqual(KeyBuilds.keyID(key), c["key_id"] as? String, name)
            // the tag the key's state is kept with: its id, else never one
            if let id = c["key_id"] as? String { XCTAssertEqual(KeyBuilds.tag(key), id, name) } else { XCTAssertTrue(KeyBuilds.tag(key).hasPrefix("~"), name) }
        }
    }

    /// 50.2 item 1, through the token provider of a Client of that key: a stored token, valid for this app and key as an
    /// SDK before 4.1.1 checked it, is sent only when the vector says so; otherwise the Client asks its own.
    func testToken() async throws {
        for c in try Self.cases("token", 9) {
            let name = try XCTUnwrap(c["name"] as? String)
            let id = c["key_id"] as? String, token = try XCTUnwrap(c["token"] as? String, name)
            let use = try XCTUnwrap(c["use"] as? Bool, name)
            let key = Self.key(id)
            XCTAssertEqual(KeyBuilds.keyID(key), id, name)
            XCTAssertEqual(KeyBuilds.tokenUse(keyID: id, token: token), use, name)
            let storage = CloudFixtures.storage()
            JSONFile<APIToken>(url: storage.appendingPathComponent("cloud/token.json"))
                .write(APIToken(token: token, attested: false, expiresAt: Date().addingTimeInterval(86_400), keyID: TokenProvider.keyID(key),
                                app: "ios:com.example.quran"))
            StubProtocol.reset(CloudFixtures.server())
            let cloud = QuranLabCloud(key: key, options: CloudFixtures.options(), storage: storage, attester: FakeAttester(isSupported: false),
                                      attestKeys: MemoryAttestKeyStore(), installKeys: CloudFixtures.installKeys)
            defer { cloud.shutdown() }
            let sent = try await XCTUnwrap(cloud.tokens).token().token
            XCTAssertEqual(sent == token, use, "\(name): the stored token is sent only when it is this key's")
            XCTAssertEqual(StubProtocol.seen("/v1/attest").count, use ? 0 : 1, "\(name): else the Client asks its own")
        }
    }

    /// 50.2 item 2, through the config store and the model gate of a Client of `key_id`: the stored config is its config
    /// in force only when it owns it, and a remembered refusal stops it only then.
    func testStored() throws {
        let signing = [CloudFixtures.signer.publicKey.rawRepresentation]
        for c in try Self.cases("stored", 6) {
            let name = try XCTUnwrap(c["name"] as? String)
            let key = try XCTUnwrap(c["key_id"] as? String, name)
            let storedKey = c["stored_key"] as? String, tokenKey = c["token_key"] as? String
            let owner = try XCTUnwrap(c["owner"] as? String, name), use = try XCTUnwrap(c["use"] as? Bool, name)
            XCTAssertEqual(KeyBuilds.owner(keyID: key, storedKey: storedKey, tokenKey: tokenKey), owner, name)
            let storage = CloudFixtures.storage()
            let r = CloudFixtures.config()
            let file = JSONFile<ConfigStore.Saved>(url: storage.appendingPathComponent("cloud/config.json"))
            file.write(ConfigStore.Saved(body: r.body, signature: r.headers["x-qlab-signature"] ?? "", keyID: r.headers["x-qlab-key-id"],
                                         etag: r.headers["etag"], pin: nil, key: storedKey))
            let config = ConfigStore(storage: storage, trustedKeys: signing, key: key, tokenKey: tokenKey)
            XCTAssertEqual(config.stateOwner, owner, name)
            XCTAssertEqual(config.current != nil, use, "\(name): the config in force")
            XCTAssertEqual(config.status, use ? "fresh" : "none", name)
            XCTAssertEqual(config.identity != nil, use, "\(name): its ETag is not this Client's")
            XCTAssertEqual(file.read().takingUnreadableAsMissing?.key, owner, "\(name): kept with its owner")
            // the remembered refusal is part of the key's stored state
            let gateStorage = CloudFixtures.storage()
            JSONFile<ModelGate.Refusal>(url: gateStorage.appendingPathComponent("cloud/model-stop.json"))
                .write(ModelGate.Refusal(status: 403, code: "app_blocked", message: "blocked", reason: "app_blocked", from: .api, key: storedKey))
            let gate = ModelGate(storage: gateStorage, key: key, owner: KeyBuilds.owner(keyID: key, storedKey: nil, tokenKey: tokenKey))
            XCTAssertEqual(gate.stop != nil, use, "\(name): the refusal stops only its key")
            gate.accepted(.api)
            XCTAssertEqual(FileManager.default.fileExists(atPath: gateStorage.appendingPathComponent("cloud/model-stop.json").path), !use,
                           "\(name): another key's answer never clears it")
        }
    }

    /// 50.2 item 3, through the store: the records as the vector has them (each key's in its own place, the one written
    /// before 4.1.1 beside the revisions), the Client's start (`claimRecords`, owner as `ConfigStore.stateOwner` finds it),
    /// then the build in use of the key's store; what the open does from it (`KeyBuilds.open`); and every other key's
    /// record as it was.
    func testInUse() throws {
        for c in try Self.cases("in_use", 16) {
            let name = try XCTUnwrap(c["name"] as? String)
            let key = try XCTUnwrap(c["key_id"] as? String, name)
            let records = try XCTUnwrap(c["records"] as? [[String: String]], name)
            let legacy = c["legacy"] as? [String: String]
            let root = CloudFixtures.storage().appendingPathComponent("models")
            let base = root.appendingPathComponent(ModelID.v4_0.name)
            for r in records {
                try Self.write(try XCTUnwrap(r["build"]), base.appendingPathComponent(".keys/\(try XCTUnwrap(r["key"]))/current"))
            }
            if let legacy { try Self.write(try XCTUnwrap(legacy["build"]), base.appendingPathComponent("current")) }
            let adopted = ModelStore.claimRecords(root: root, key: key, owner: legacy?["owner"] ?? key).contains(ModelID.v4_0.name)
            let store = ModelStore(root: root, verifier: .standard, installKeys: CloudFixtures.installKeys, key: key)
            let inUse = store.currentRevision(.v4_0)
            XCTAssertEqual(inUse, c["in_use"] as? String, name)
            XCTAssertEqual(adopted, c["adopted"] as? Bool, name)
            XCTAssertEqual(KeyBuilds.open(inUse: inUse, config: c["config"] as? String), c["open"] as? String, name)
            for r in records where r["key"] != key {
                let other = ModelStore(root: root, verifier: .standard, installKeys: CloudFixtures.installKeys, key: r["key"])
                XCTAssertEqual(other.currentRevision(.v4_0), r["build"], "\(name): the other key's record is its own still")
            }
        }
    }

    /// 50.2 item 4, through the store's prune: a switch of the key whose record is the first (`activate`, its prune), else a
    /// prune; the revision folders left are the vector's.
    func testPruneKeeps() throws {
        let cases = try Self.cases("prune_keeps", 5)
        var builds = Set<String>()
        for c in cases {
            for r in (c["records"] as? [[String: String]]) ?? [] { if let b = r["build"] { builds.insert(b) } }
            for k in ["legacy", "keep"] { if let b = c[k] as? String { builds.insert(b) } }
        }
        let production = "kr5ghj3zb5u6"
        for c in cases {
            let name = try XCTUnwrap(c["name"] as? String)
            let records = try XCTUnwrap(c["records"] as? [[String: String]], name)
            let root = CloudFixtures.storage().appendingPathComponent("models")
            let base = root.appendingPathComponent(ModelID.v4_0.name)
            for b in builds { try Self.write("{}", base.appendingPathComponent(b).appendingPathComponent(ModelManifest.fileName)) }
            for r in records {
                try Self.write(try XCTUnwrap(r["build"]), base.appendingPathComponent(".keys/\(try XCTUnwrap(r["key"]))/current"))
            }
            if let legacy = c["legacy"] as? String { try Self.write(legacy, base.appendingPathComponent("current")) }
            let store = ModelStore(root: root, verifier: .standard, installKeys: CloudFixtures.installKeys, key: production)
            if let keep = c["keep"] as? String { try store.activate(.v4_0, revision: keep) } else { store.prune(.v4_0) }
            let left = ((try? FileManager.default.contentsOfDirectory(atPath: base.path)) ?? []).filter { ModelStore.safeName($0) }.sorted()
            XCTAssertEqual(left, try XCTUnwrap(c["kept"] as? [String], name), name)
        }
    }
}

// Debug builds only: the Client tests stand in for the Core through StagingHooks.core, which a release build does not have.
#if DEBUG
/// SDK 4.1.1, contract 50.6 items 1 and 2, through the public Client (the stub server and the Core's stand-in of
/// NoWaitTests and UpdateTrialTests): two keys of one app on one storage folder, one Client after the other, as an app's
/// debug build (development key) and release build (production key) on one device. The server answers each key's
/// token with a token that names it, and each key's config with that key's build.
final class KeyBuilds50ClientTests: XCTestCase {
    typealias Build = UpdateTrialTests.Build

    static let production = "kr5ghj3zb5u6", development = "kgo32vfzjoxh"
    static func key(_ id: String) -> String { "qlk_v1_\(id)_AbCdEfGhIjKlMnOpQrStUv" }

    override func tearDown() {
        NoWaitHarness.tearDown()
        UpdateTrialTests.events.withLock { $0 = [] }
        UpdateTrialTests.kept.withLock { $0 = [] }
        super.tearDown()
    }

    /// An app token that names `id` (its payload real base64url JSON, its signature made up).
    static func token(_ id: String) -> String {
        let claims: [String: Any] = ["v": 1, "app": "ios:com.example.quran", "att": false, "exp": 1_797_000_000, "k": id]
        return "qlt_v1." + (try! JSONSerialization.data(withJSONObject: claims, options: [.sortedKeys])).base64URL + ".sig"
    }

    /// The key a request's bearer token names.
    static func bearerKey(_ s: StubProtocol.Seen) -> String? {
        guard let auth = s.headers["authorization"], auth.hasPrefix("Bearer ") else { return nil }
        return KeyBuilds.tokenKey(String(auth.dropFirst("Bearer ".count)))
    }

    /// The server: each key's token names it, each key's config names its build in `configs`; every build's manifest and
    /// files by its own folder.
    static func serve(_ configs: [String: Build], builds: [Build]) {
        let replies = configs.mapValues { CloudFixtures.config(models: ["Quran-Lab/tajweedformer-v4": $0.build]) }
        let api = CloudFixtures.server()
        StubProtocol.reset { (s: StubProtocol.Seen) -> StubProtocol.Reply in
            switch s.path {
            case "/v1/attest":
                guard let id = KeyBuilds.keyID(s.headers["x-qlab-key"]) else { return .json(["error": "invalid_key"], status: 401) }
                return .json(["token": token(id), "expires_in": 86_400, "attested": false])
            case "/v1/config":
                guard let k = bearerKey(s), let reply = replies[k] else { return .json(["error": "invalid_token"], status: 401) }
                return reply
            default:
                guard let p = TwoContextBuild.path(s) else { return api(s) }
                guard let b = builds.first(where: { s.url.path.contains($0.build) }) else { return StubProtocol.Reply(status: 404) }
                if p == ModelManifest.fileName { return StubProtocol.Reply(status: 200, headers: ["content-type": "application/json"], body: b.data) }
                guard let d = TwoContextBuild.data(p) else { return StubProtocol.Reply(status: 404) }
                return ModelDownloadTests.served(s, data: d)
            }
        }
    }

    /// A Client of `id`'s key on `storage`, as an app makes it.
    static func client(_ storage: URL, _ id: String) throws -> TajweedClient {
        let o = NoWaitHarness.options(storage), key = key(id)
        return try TajweedClient(key: key, configuration: o, cloud: { (dir: URL) -> QuranLabCloud? in
            QuranLabCloud(key: key, options: o, storage: dir, attester: FakeAttester(isSupported: false),
                          attestKeys: MemoryAttestKeyStore(), installKeys: CloudFixtures.installKeys)
        })
    }

    /// `id`'s view of the store: its current-build record as its Client reads it.
    static func store(_ storage: URL, _ id: String) -> ModelStore {
        ModelStore(root: storage.appendingPathComponent("models"), verifier: .standard, installKeys: CloudFixtures.installKeys, key: id)
    }

    static func revisions(_ storage: URL) -> [String] {
        let base = storage.appendingPathComponent("models/v4.0")
        return ((try? FileManager.default.contentsOfDirectory(atPath: base.path)) ?? []).filter { ModelStore.safeName($0) }.sorted()
    }

    /// The model requests (the manifest and every file) from `index` on.
    static func modelRequests(from index: Int) -> [String] { NoWaitHarness.modelRequests(from: index).compactMap { TwoContextBuild.path($0) } }

    func builds() throws -> (production: Build, development: Build, other: Build) {
        NoWaitHarness.setUp(connection: .unmetered)
        UpdateTrialTests.standIn()
        return (try TwoContextBuild.manifest(revision: "keys-50-production"), try TwoContextBuild.manifest(revision: "keys-50-development"),
                try TwoContextBuild.manifest(revision: "keys-50-development-next"))
    }

    /// 50.6 item 1, the report of 2026-12-12: the development key's Client installs its build, then the production key's
    /// Client on the same folder never opens it (to 4.1.0 it did: one build in use per folder). It uses only its own
    /// stored config and token, and installs and opens its own build; the development key's Client then opens its own
    /// build again from the device, and neither build was pruned.
    func testTwoKeysOnOneFolderEachOpenOnlyTheirOwnBuild() async throws {
        let b = try builds()
        Self.serve([Self.production: b.production, Self.development: b.development], builds: [b.production, b.development])
        let storage = CloudFixtures.storage()
        let dev = try Self.client(storage, Self.development)
        let devModel = try await dev.model()
        XCTAssertEqual(devModel.build, b.development.build)
        dev.close()

        // the development key's stored config is no config of the production key, and its stored token is not sent
        let signing = [CloudFixtures.signer.publicKey.rawRepresentation]
        let tokenKey = KeyBuilds.storedTokenKey(storage: storage)
        XCTAssertEqual(tokenKey, Self.development)
        XCTAssertNil(ConfigStore(storage: storage, trustedKeys: signing, key: Self.production, tokenKey: tokenKey).current)
        XCTAssertNotNil(ConfigStore(storage: storage, trustedKeys: signing, key: Self.development, tokenKey: tokenKey).current)
        let before = StubProtocol.seen.count
        let prod = try Self.client(storage, Self.production)
        let prodModel = try await prod.model()
        XCTAssertEqual(prodModel.build, b.production.build, "the production key opens its own build, never the development key's")
        let after = Array(StubProtocol.seen.dropFirst(before))
        XCTAssertTrue(after.contains { $0.path == "/v1/attest" && $0.headers["x-qlab-key"] == Self.key(Self.production) },
                      "it asked a token of its own")
        XCTAssertTrue(after.contains { $0.path == "/v1/config" && Self.bearerKey($0) == Self.production }, "its config with its own token")
        XCTAssertEqual(KeyBuilds.storedTokenKey(storage: storage), Self.production)
        prod.close()
        XCTAssertEqual(Self.store(storage, Self.production).currentRevision(.v4_0), "keys-50-production")
        XCTAssertEqual(Self.store(storage, Self.development).currentRevision(.v4_0), "keys-50-development", "the development key's record stays")
        XCTAssertEqual(Self.revisions(storage), ["keys-50-development", "keys-50-production"], "neither build is pruned")

        // the development key again: its own build, from the device
        let mark = StubProtocol.seen.count
        let again = try Self.client(storage, Self.development)
        defer { again.close() }
        let reopened = try await again.model()
        XCTAssertEqual(reopened.build, b.development.build)
        XCTAssertEqual(Self.modelRequests(from: mark), [], "nothing downloaded again")
        XCTAssertEqual(Self.revisions(storage), ["keys-50-development", "keys-50-production"])
    }

    /// 50.2 item 4: the production key's config names the build the development key already installed: its first install
    /// verifies the files on the device and asks its lease, and downloads nothing.
    func testAFirstInstallOfABuildAnotherKeyHoldsDownloadsNothing() async throws {
        let b = try builds()
        Self.serve([Self.production: b.development, Self.development: b.development], builds: [b.development])
        let storage = CloudFixtures.storage()
        let dev = try Self.client(storage, Self.development)
        _ = try await dev.model()
        dev.close()
        let mark = StubProtocol.seen.count
        UpdateTrialTests.events.withLock { $0 = [] }
        let prod = try Self.client(storage, Self.production)
        defer { prod.close() }
        let model = try await prod.model()
        XCTAssertEqual(model.build, b.development.build)
        XCTAssertEqual(Self.modelRequests(from: mark), [], "the files on the device are used")
        XCTAssertTrue(UpdateTrialTests.events.withLock { $0 }.contains("lease \(b.development.build)"), "its lease asked, as at any first install")
        XCTAssertEqual(Self.store(storage, Self.production).currentRevision(.v4_0), "keys-50-development", "now its own build in use too")
        XCTAssertEqual(Self.store(storage, Self.development).currentRevision(.v4_0), "keys-50-development")
        XCTAssertEqual(Self.revisions(storage), ["keys-50-development"])
    }

    /// 50.6 item 2: a store written before section 50 (its config and its current-build record name no key, no key holds
    /// the plain records) whose stored token names the development key. The production key's Client leaves that record
    /// to the development key and installs its own build; the development key's Client adopts it in place and opens its
    /// build with no download.
    func testAStoreWrittenBefore50IsTheKeysItsStoredTokenNames() async throws {
        let b = try builds()
        Self.serve([Self.production: b.production, Self.development: b.development], builds: [b.production, b.development])
        let storage = CloudFixtures.storage()
        let dev = try Self.client(storage, Self.development)
        _ = try await dev.model()
        dev.close()
        try Self.asWrittenBefore50(storage)
        XCTAssertEqual(KeyBuilds.storedTokenKey(storage: storage), Self.development)

        let prod = try Self.client(storage, Self.production)
        let prodModel = try await prod.model()
        XCTAssertEqual(prodModel.build, b.production.build, "a first install of its own build, not the record before 50")
        prod.close()
        XCTAssertEqual(ModelStore.readPlainKey(root: storage.appendingPathComponent("models")), Self.development, "the old record is the development key's")
        XCTAssertEqual(Self.store(storage, Self.development).currentRevision(.v4_0), "keys-50-development")

        let mark = StubProtocol.seen.count
        let again = try Self.client(storage, Self.development)
        defer { again.close() }
        let reopened = try await again.model()
        XCTAssertEqual(reopened.build, b.development.build, "adopted by its key")
        XCTAssertEqual(Self.modelRequests(from: mark), [], "with no download")
        XCTAssertEqual(Self.revisions(storage), ["keys-50-development", "keys-50-production"])
    }

    /// 50.6 item 2, the other half: with no stored token that names a key, the store written before section 50 is the
    /// Client's own key's, which opens its build in use with no download.
    func testAStoreWrittenBefore50WithNoTokenIsTheClientsOwn() async throws {
        let b = try builds()
        Self.serve([Self.production: b.production, Self.development: b.development], builds: [b.production, b.development])
        let storage = CloudFixtures.storage()
        let dev = try Self.client(storage, Self.development)
        _ = try await dev.model()
        dev.close()
        try Self.asWrittenBefore50(storage)
        try FileManager.default.removeItem(at: storage.appendingPathComponent("cloud/token.json"))
        let mark = StubProtocol.seen.count
        let again = try Self.client(storage, Self.development)
        defer { again.close() }
        let reopened = try await again.model()
        XCTAssertEqual(reopened.build, b.development.build)
        XCTAssertEqual(Self.modelRequests(from: mark), [])
        XCTAssertEqual(ModelStore.readPlainKey(root: storage.appendingPathComponent("models")), Self.development)
    }

    /// 50.2 item 3 (`activatePendingAfterTrial`): the development key's update is downloaded and pending, its lease kept;
    /// the production key's Client opens its own build and never tries or switches to the development key's pending build
    /// (to 4.1.0 the pending build was the folder's, and the production key's open made it current and opened it).
    func testAnotherKeysPendingBuildIsNeverActivated() async throws {
        let b = try builds()
        Self.serve([Self.production: b.production, Self.development: b.development], builds: [b.production, b.development, b.other])
        let storage = CloudFixtures.storage()
        let dev = try Self.client(storage, Self.development)
        try await dev.prefetch()
        let devCloud = try XCTUnwrap(QuranLab.cloud)
        Self.serve([Self.production: b.production, Self.development: b.other], builds: [b.production, b.development, b.other])
        _ = await devCloud.refreshConfig()
        let outcome = await devCloud.checkForUpdate()
        guard case .pending = outcome else { dev.close(); return XCTFail("the development key's update: \(outcome)") }
        XCTAssertEqual(devCloud.store.pendingRevision(.v4_0), "keys-50-development-next")
        dev.close()

        let prod = try Self.client(storage, Self.production)
        defer { prod.close() }
        let prodCloud = try XCTUnwrap(QuranLab.cloud)
        XCTAssertNil(prodCloud.store.pendingRevision(.v4_0), "no pending build of its own")
        let model = try await prod.model()
        XCTAssertEqual(model.build, b.production.build)
        XCTAssertFalse(UpdateTrialTests.events.withLock { $0 }.contains("trial \(b.other.build)"), "the other key's pending build is never tried")
        let devStore = Self.store(storage, Self.development)
        XCTAssertEqual(devStore.currentRevision(.v4_0), "keys-50-development", "the development key's build in use is as it was")
        XCTAssertEqual(devStore.pendingRevision(.v4_0), "keys-50-development-next", "and its update still pending, for its own Client")
        XCTAssertEqual(Self.revisions(storage), ["keys-50-development", "keys-50-development-next", "keys-50-production"])
    }

    /// The state of `storage` as an SDK before 4.1.1 left it: no key holds the plain records, and the stored config and
    /// remembered refusal name no key.
    static func asWrittenBefore50(_ storage: URL) throws {
        let models = storage.appendingPathComponent("models")
        try FileManager.default.removeItem(at: ModelStore.plainKeyFile(root: models))
        let file = JSONFile<ConfigStore.Saved>(url: storage.appendingPathComponent("cloud/config.json"))
        var saved = try XCTUnwrap(file.read().takingUnreadableAsMissing)
        saved.key = nil
        file.write(saved)
        XCTAssertNotNil(ModelStore.readPointer(models.appendingPathComponent("v4.0"), "current"), "the record beside the revisions")
        XCTAssertFalse(FileManager.default.fileExists(atPath: models.appendingPathComponent("v4.0/.keys").path))
    }
}
#endif
