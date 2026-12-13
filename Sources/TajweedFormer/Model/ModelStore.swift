import Foundation
import QuranLabCore

/// Resolves a model in the configured order and keeps the SDK's own copies.
///
/// The store lives in `<storage>/models/<model>/`: one folder per revision (only this device's download profile in
/// it), a `current` pointer file naming the one in use and `previous` the one before. A download goes to
/// `.download-<cdn revision>` (kept across launches, so it resumes), is verified, then renamed into place and the
/// pointer switched with an atomic write: a crash at any point leaves the old revision in use.
///
/// Since 3.1.0 the store opens only a build this Client downloaded itself (the install record, `InstallRecord`):
/// a revision folder without a valid record of this device is not opened, it is deleted, and the build is
/// downloaded. The app bundle is no longer a source of a model (`QuranLabModels/<model id>/` was, to 3.0.1).
///
/// SDK 4.1.1: the pointer files are the current-build record of one key, and each key has
/// its own (`records`): a Client opens, trials against, re-leases and keeps only its own key's build in use. The pointer
/// files beside the revisions are the record of the key `cloud/record-key` names (`plainKey`): the key that owned the
/// stored state when the first Client of 4.1.1 started here (`claimRecords`), so an install with one key keeps its
/// files where they always were. Every other key keeps its record in `<model>/.keys/<key>/`. The revision folders stay
/// shared: any key whose record names a build uses its folder, and a prune keeps every build that any key's record names.
struct ModelStore: Sendable {
    let root: URL
    let verifier: ManifestVerifier
    let updates: UpdatePolicy
    /// Where the device key of the install record lives.
    let installKeys: any InstallKeyStoring
    /// SDK 4.1.1: the key whose current-build records this store reads and writes
    /// (`KeyBuilds.tag`). Nil: a store of no key (no Client's key), which reads the pointer files beside the revisions,
    /// as every store did before 4.1.1.
    let key: String?
    /// The key whose records are the pointer files beside the revisions (`cloud/record-key`), as the store found it when
    /// it was made; nil while no key holds them (they are then no key's, and every key keeps its own in `.keys`).
    let plainKey: String?

    init(config: QuranLab.Configuration) {
        root = config.storageDirectory.appendingPathComponent("models")
        verifier = .standard
        updates = config.options.updates
        installKeys = KeychainInstallKeyStore(file: KeychainInstallKeyStore.fileURL(storage: config.storageDirectory))
        key = nil
        plainKey = nil
    }

    init(root: URL, verifier: ManifestVerifier, updates: UpdatePolicy = .automatic,
         installKeys: any InstallKeyStoring = KeychainInstallKeyStore(), key: String? = nil) {
        self.root = root
        self.verifier = verifier
        self.updates = updates
        self.installKeys = installKeys
        self.key = key
        plainKey = key == nil ? nil : Self.readPlainKey(root: root)
    }

    /// SDK 4.1.1: the folder of each model that holds the other keys' current-build records (`<model>/.keys/<key>/`).
    static let keysFolder = ".keys"
    static let pointers = ["current", "previous", "pending"]

    /// SDK 4.1.1: where this store's key keeps its current-build record of `id` (`current`,
    /// `previous`, `pending`): the model's folder itself for the key that holds the plain records (and for a store of no
    /// key), else `<model>/.keys/<key>/`.
    func records(_ id: ModelID) -> URL { records(of: base(id)) }

    private func records(of base: URL) -> URL {
        guard let key, key != plainKey else { return base }
        return base.appendingPathComponent(Self.keysFolder, isDirectory: true).appendingPathComponent(key, isDirectory: true)
    }

    /// Every folder of `id` that holds a current-build record: the model's folder (the plain records) and each key's in
    /// `.keys`.
    func recordFolders(_ id: ModelID) -> [URL] { Self.recordFolders(base(id)) }

    private static func recordFolders(_ base: URL) -> [URL] {
        let keys = base.appendingPathComponent(keysFolder, isDirectory: true)
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: keys.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
        return [base] + names.map { keys.appendingPathComponent($0, isDirectory: true) }
    }

    /// The revisions any key's current-build record of `id` names (its current, previous and pending), the plain records
    /// included: the files of these builds stay (50.2 item 4).
    func namedRevisions(_ id: ModelID) -> Set<String> {
        var out = Set<String>()
        for dir in recordFolders(id) { for p in Self.pointers { if let r = pointer(dir, p) { out.insert(r) } } }
        return out
    }

    /// Whether a current-build record of `id` other than this store's own names `revision`.
    private func namedByOthers(_ id: ModelID, _ revision: String) -> Bool {
        let own = records(id).standardizedFileURL.path
        return recordFolders(id).contains { dir in
            dir.standardizedFileURL.path != own && Self.pointers.contains { pointer(dir, $0) == revision }
        }
    }

    /// SDK 4.1.1: the file that names the key whose records are the pointer files beside the revisions.
    static func plainKeyFile(root: URL) -> URL { root.deletingLastPathComponent().appendingPathComponent("cloud/record-key") }

    /// The key `cloud/record-key` names, nil when none is named (or it cannot be read now: every key then keeps its own
    /// record in `.keys`, and the plain records, no key's, keep their builds).
    static func readPlainKey(root: URL) -> String? {
        let v = (try? String(contentsOf: plainKeyFile(root: root), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let v, !v.isEmpty, !v.contains("/"), !v.hasPrefix(".") else { return nil }
        return v
    }

    /// SDK 4.1.1, at a keyed Client's start before its store is made: while no key holds the
    /// plain records, they become the records of `owner`, the key that owns the stored state (`ConfigStore.stateOwner`;
    /// nil: `key`). A record written before 4.1.1 names no key: it is that key's record, and that key's Client adopts it
    /// where it is. A key that already keeps a record of its own in `.keys` keeps it: its record wins over one written
    /// before 4.1.1, and takes the plain place. Returns the models whose record became `key`'s own (adopted).
    @discardableResult
    static func claimRecords(root: URL, key: String, owner: String?) -> [String] {
        guard readPlainKey(root: root) == nil else { return [] }
        let owner = owner ?? key
        let fm = FileManager.default
        let file = plainKeyFile(root: root)
        do {
            try StorageProtection.makeFolder(file.deletingLastPathComponent())
            try Data(owner.utf8).write(to: file, options: StorageProtection.atomic)
        } catch {
            // no key holds the plain records yet: each key keeps its own in `.keys` meanwhile, and this is tried at the next
            // start
            return []
        }
        ownership.lock()
        defer { ownership.unlock() }
        var adopted: [String] = []
        for name in ((try? fm.contentsOfDirectory(atPath: root.path)) ?? []).sorted() where !name.hasPrefix(".") {
            let b = root.appendingPathComponent(name, isDirectory: true)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: b.path, isDirectory: &isDir), isDir.boolValue else { continue }
            let kept = b.appendingPathComponent(keysFolder, isDirectory: true).appendingPathComponent(owner, isDirectory: true)
            if readPointer(kept, "current") != nil {
                // the owning key's own record wins: it takes the plain place, the record written before 4.1.1 goes
                for p in pointers {
                    try? fm.removeItem(at: b.appendingPathComponent(p))
                    if fm.fileExists(atPath: kept.appendingPathComponent(p).path) {
                        try? fm.moveItem(at: kept.appendingPathComponent(p), to: b.appendingPathComponent(p))
                    }
                }
                try? fm.removeItem(at: kept)
            } else if owner == key, readPointer(b, "current") != nil {
                adopted.append(name)
            }
        }
        return adopted
    }

    /// The store of the Client in force: its server client's (with that client's key store), else one over the
    /// configuration.
    static var standard: ModelStore { QuranLab.cloud?.store ?? ModelStore(config: QuranLab.configuration) }

    func resolve(_ id: ModelID, sources: [ModelSource], context: String?) async throws(RecognizerError) -> ModelFolder {
        var firstFailure: RecognizerError?
        let order = sources
        if order.contains(.cache) { await activatePendingAfterTrial(id) }
        for source in order {
            do throws(RecognizerError) {
                if let model = try await load(id, from: source, context: context) { return model }
            } catch {
                if firstFailure == nil { firstFailure = error }
            }
        }
        throw firstFailure ?? .modelMissing("\(id) is in none of \(sources)")
    }

    /// The model from one source, or nil when that source does not have it (or not the context asked for).
    func load(_ id: ModelID, from source: ModelSource, context: String?) async throws(RecognizerError) -> ModelFolder? {
        let verifier = self.verifier
        func usable(_ m: ModelFolder?) -> ModelFolder? {
            guard let m else { return nil }
            if let context, !m.isUsable(context: context) { return nil }
            return m
        }
        switch source {
        case .directory(let url):
            return usable(try await Self.verified(url, id, verifier))
        case .cache:
            // only a build this Client downloaded itself: anything else in the store is deleted here, and the caller
            // downloads the build
            guard let dir = try ownedDirectory(id, discard: true) else { return nil }
            return usable(try await Self.verified(dir, id, verifier))
        case .cdn:
            guard let cloud = QuranLab.cloud else { return nil }
            let outcome = await cloud.install(id, context: context, activate: true)
            guard case .installed(let m, _) = outcome else {
                if case .failed(let e) = outcome { throw e }
                return nil
            }
            return usable(m)
        }
    }

    private static func verified(_ dir: URL, _ id: ModelID, _ verifier: ManifestVerifier) async throws(RecognizerError) -> ModelFolder? {
        guard FileManager.default.fileExists(atPath: dir.appendingPathComponent(ModelManifest.fileName).path) else { return nil }
        return try await detached { () throws(RecognizerError) in try ModelFolder.open(directory: dir, verifier: verifier, expecting: id) }
    }

    func base(_ id: ModelID) -> URL { root.appendingPathComponent(id.name) }

    /// The cached revision to use: the pinned one if pinned, else `current`.
    func cachedDirectory(_ id: ModelID) -> URL? {
        let revision: String?
        if case .pinned(let r) = updates { revision = r } else { revision = pointer(records(id), "current") }
        guard let revision, Self.safeName(revision) else { return nil }
        let dir = base(id).appendingPathComponent(revision)
        return FileManager.default.fileExists(atPath: dir.path) ? dir : nil
    }

    // MARK: the install record

    /// How a revision folder of this store stands to this Client: its own when it holds a valid install record of
    /// this device for the build its manifest.json is. The key store is asked first.
    func standing(of dir: URL) -> InstallStanding {
        if case .failed(let why) = installKeys.load() { return .keyStoreFailed(why) }
        switch InstallRecord.storedBuild(dir) {
        case .missing: return .notOwn("the folder has no manifest")
        // a manifest that is there and cannot be read is not "no manifest" (3.1.4)
        case .unreadable(let why): return .unreadable(why.why)
        case .value(let build): return InstallRecord.standing(of: dir, build: build, keys: installKeys)
        }
    }

    /// The cached revision's folder when it is this Client's own finished download; nil when there is none. A
    /// folder that is not the Client's is deleted with `discard` (its pointer files with it), never opened. A key
    /// store that fails throws `storageFailed`: nothing is opened and nothing is deleted.
    func ownedDirectory(_ id: ModelID, discard: Bool) throws(RecognizerError) -> URL? {
        // one at a time with `putInPlace`: a folder is judged and deleted in one step, so the download that the
        // launch's update check has just put in place is never the one deleted
        Self.ownership.lock()
        defer { Self.ownership.unlock() }
        guard let dir = cachedDirectory(id) else { return nil }
        switch standing(of: dir) {
        case .own(.installed):
            return dir
        case .keyStoreFailed(let why):
            throw .storageFailed(InstallRecord.keyStoreMessage(why))
        case .unreadable(let why):
            // nothing is opened and nothing is deleted; the caller downloads nothing
            throw .storageFailed(InstallRecord.unreadableMessage(why))
        case .own(.downloading), .notOwn:
            if discard { self.discard(id, folder: dir) }
            return nil
        }
    }

    /// Deletes a revision folder that is not the Client's, and the pointer files of this key's record that name it.
    func discard(_ id: ModelID, folder: URL) {
        let fm = FileManager.default
        try? fm.removeItem(at: folder)
        let b = records(id)
        for p in Self.pointers where pointer(b, p) == folder.lastPathComponent {
            try? fm.removeItem(at: b.appendingPathComponent(p))
        }
    }

    /// The start of a download into `folder` (the download folder of a build): a folder that holds this device's
    /// record of `build` goes on where it stopped; any other folder there is not the Client's and is deleted first,
    /// none of its files reused. Then the record is written with the state `downloading`, before the first file is
    /// asked for.
    func beginDownload(_ folder: URL, build: String) throws(RecognizerError) {
        if FileManager.default.fileExists(atPath: folder.path) {
            switch InstallRecord.standing(of: folder, build: build, keys: installKeys) {
            case .own:
                return
            case .keyStoreFailed(let why):
                throw .storageFailed(InstallRecord.keyStoreMessage(why))
            case .unreadable(let why):
                // a partial download whose record cannot be read is neither resumed nor deleted
                throw .storageFailed(InstallRecord.unreadableMessage(why))
            case .notOwn:
                try? FileManager.default.removeItem(at: folder)
            }
        }
        try InstallRecord.write(.downloading, build: build, in: folder, keys: installKeys)
        Self.excludeFromBackup(root)
    }

    /// SDK 4.0.5: the models folder (the builds, their kept bytes and the owed records) is not
    /// backed up: a model comes only from Quran Lab's hosts through the Client, and a backup restored elsewhere could
    /// not open it (its install record is this device's). Nothing is made when the folder is not there yet.
    static func excludeFromBackup(_ root: URL) {
        guard FileManager.default.fileExists(atPath: root.path) else { return }
        var url = root
        if (try? url.resourceValues(forKeys: [.isExcludedFromBackupKey]))?.isExcludedFromBackup == true { return }
        var v = URLResourceValues()
        v.isExcludedFromBackup = true
        try? url.setResourceValues(v)
    }

    /// Every file of the download profile is on disk and verified: the record says `installed`.
    func finishDownload(_ folder: URL, build: String) throws(RecognizerError) {
        try InstallRecord.write(.installed, build: build, in: folder, keys: installKeys)
    }

    /// Judging a folder of the store and putting a download in place, one at a time in the process.
    private static let ownership = NSLock()

    /// A finished download becomes a revision of the store: its record says `installed`, the folder is renamed
    /// into place, and it becomes the current revision (`current`) or the pending one.
    func putInPlace(_ folder: URL, id: ModelID, cdnRevision: String, build: String, current: Bool) throws(RecognizerError) -> ModelFolder {
        Self.ownership.lock()
        defer { Self.ownership.unlock() }
        try finishDownload(folder, build: build)
        let model = try place(folder, id: id, cdnRevision: cdnRevision)
        if current { try activate(id, revision: model.revision) } else { try markPending(id, revision: model.revision) }
        return model
    }

    static func safeName(_ s: String) -> Bool {
        !s.isEmpty && !s.contains("/") && !s.hasPrefix(".") && !pointers.contains(s)
    }

    /// The download folder for a CDN revision (kept across launches so a download resumes).
    func downloadFolder(_ id: ModelID, cdnRevision: String) -> URL {
        base(id).appendingPathComponent(".download-" + cdnRevision.filter { $0.isLetter || $0.isNumber || "._-+".contains($0) })
    }

    /// Moves a completed download into the store as revision `manifest.revision`, verifies it there, and returns it.
    /// The CDN revision travels with it in `.source`.
    func place(_ folder: URL, id: ModelID, cdnRevision: String?) throws(RecognizerError) -> ModelFolder {
        let m = try ModelManifest.read(folder)
        guard Self.safeName(m.revision) else { throw .manifestInvalid("bad revision name") }
        let fm = FileManager.default
        let final = base(id).appendingPathComponent(m.revision)
        if let cdnRevision { try? Data(cdnRevision.utf8).write(to: folder.appendingPathComponent(".source"), options: StorageProtection.inPlace) }
        // download leftovers never travel with a model
        if let e = fm.enumerator(atPath: folder.path) {
            var parts: [String] = []
            while let p = e.nextObject() as? String { if p.hasSuffix(".part") || p.hasPrefix(".rebuild") { parts.append(p) } }
            for p in parts { try? fm.removeItem(at: folder.appendingPathComponent(p)) }
        }
        do {
            if fm.fileExists(atPath: final.path) {
                // SDK 4.1.1 (50.2 item 4): or another key's record names it: its folder is shared, never replaced
                if pointer(records(id), "current") == m.revision || namedByOthers(id, m.revision) {
                    // the same revision is in use: keep it, add any file it lacks (another context)
                    for f in m.files {
                        let src = folder.appendingPathComponent(f.localPath), dst = final.appendingPathComponent(f.localPath)
                        guard fm.fileExists(atPath: src.path), !fm.fileExists(atPath: dst.path) else { continue }
                        try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try fm.moveItem(at: src, to: dst)
                    }
                    try? fm.removeItem(at: folder)
                } else {
                    try fm.removeItem(at: final)
                    try fm.moveItem(at: folder, to: final)
                }
            } else {
                try fm.moveItem(at: folder, to: final)
            }
        } catch {
            throw .storageFailed("cannot place the model: \(error.localizedDescription)")
        }
        return try ModelFolder.open(directory: final, verifier: verifier, expecting: id)
    }

    func pointer(_ base: URL, _ name: String) -> String? { Self.readPointer(base, name) }

    static func readPointer(_ base: URL, _ name: String) -> String? {
        // unreadable is taken as not there here, because the worst it costs is that the model is downloaded again;
        // while the install record or the manifest of a build cannot be read, that build is neither deleted nor
        // replaced (`standing`)
        let v = (try? String(contentsOf: base.appendingPathComponent(name), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let v, safeName(v) else { return nil }
        return v
    }

    /// Makes `revision` current (the old current becomes previous) and drops everything else but a pending revision
    /// and resumable downloads.
    func activate(_ id: ModelID, revision: String) throws(RecognizerError) {
        let b = records(id)
        do {
            try StorageProtection.makeFolder(b)
            if let old = pointer(b, "current"), old != revision {
                try Data(old.utf8).write(to: b.appendingPathComponent("previous"), options: StorageProtection.atomic)
            }
            try Data(revision.utf8).write(to: b.appendingPathComponent("current"), options: StorageProtection.atomic)
        } catch {
            throw .storageFailed("cannot activate the model: \(error.localizedDescription)")
        }
        // SDK 4.1.0: the record (a temporary file renamed over it) is confirmed, read back naming the
        // new build, before anything of the old build goes; one that does not read back prunes nothing
        guard pointer(b, "current") == revision else { throw .storageFailed("the current-build record does not read back as \(revision)") }
        if pointer(b, "pending") == revision { try? FileManager.default.removeItem(at: b.appendingPathComponent("pending")) }
        prune(id)
    }

    /// Keeps current, previous and pending; removes other revisions (downloads in progress stay). SDK 4.1.1 (contract
    /// 50.2 item 4): the builds of every key's record are kept, and of the record written before 4.1.1.
    func prune(_ id: ModelID) {
        let fm = FileManager.default
        let b = base(id)
        var keep = Set(Self.pointers + [Self.keysFolder])
        keep.formUnion(namedRevisions(id))
        for name in (try? fm.contentsOfDirectory(atPath: b.path)) ?? [] where !keep.contains(name) && !name.hasPrefix(".download-") {
            try? fm.removeItem(at: b.appendingPathComponent(name))
        }
    }

    /// Removes the store folders of every model id but the one in use, and returns their names (4.0.1; 3.0.2's rule,
    /// in 4.0's store). `model` is the model in use: a folder that is the `current` revision of its id in this store.
    /// Before, nothing removed another id's folders, so after a move to another model id the old one's files stayed
    /// for ever. Only `models/<id>` folders go: the sharing outbox, the learner's choices, the lease and the Core's
    /// state live outside this store and are never touched. The rules, each with its test (ModelStoreOtherIDsTests):
    /// - only folders of this store that are model folders as the store makes them (`isStoreFolder`); a file, or a
    ///   folder that holds anything else, is left alone, and so is `recommended.json`;
    /// - never before the model in use is current: a model that is not the `current` revision of its id here (a
    ///   staged one, a folder outside the store) removes nothing, so a failed install of a new id leaves the old id
    ///   whole;
    /// - the id in use is not touched: its `current`, its `previous` and a pending revision stay;
    /// - the ids in `keeping` stay whatever they hold: the id of a Model that is open (`ModelsInUse`, and the Core's
    ///   open model), of the model a Client is opening, and of a download under way (an install running, or ranges
    ///   the background session still carries);
    /// - an install that is pinned (`UpdatePolicy.pinned`; a version pin is the caller's to check) stays as it is;
    /// - SDK 4.1.1: an id another key's record names a build of stays (that key's model in use).
    @discardableResult
    func removeOtherModels(inUse model: ModelFolder, keeping: Set<String> = []) -> [String] {
        if case .pinned = updates { return [] }
        let fm = FileManager.default
        let id = model.id
        guard let current = currentRevision(id),
              model.directory.resolvingSymlinksInPath().path == base(id).appendingPathComponent(current).resolvingSymlinksInPath().path else {
            return []
        }
        var removed: [String] = []
        for name in ((try? fm.contentsOfDirectory(atPath: root.path)) ?? []).sorted()
            where name != id.name && !name.hasPrefix(".") && !keeping.contains(name) {
            let other = root.appendingPathComponent(name)
            guard Self.isStoreFolder(other), !heldByOtherKeys(ModelID(name, repository: "", folder: "")) else { continue }
            if (try? fm.removeItem(at: other)) != nil { removed.append(name) }
        }
        return removed
    }

    /// Whether a key other than this store's has a current-build record of `id`. The plain records while no key holds
    /// them are no key's (an earlier SDK's move to another id left them), and go as before.
    private func heldByOtherKeys(_ id: ModelID) -> Bool {
        let own = records(id).standardizedFileURL.path, plain = base(id).standardizedFileURL.path
        return recordFolders(id).contains { dir in
            let path = dir.standardizedFileURL.path
            return path != own && (path != plain || plainKey != nil) && pointer(dir, "current") != nil
        }
    }

    /// The model id whose store folder holds `dir` (`models/<id>/...`), when it is in this store.
    func modelName(of dir: URL) -> String? {
        let r = root.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let d = dir.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        guard d.count > r.count, Array(d.prefix(r.count)) == r else { return nil }
        return d[r.count]
    }

    /// Whether `dir` is a model id's folder as this store makes one: a folder that holds nothing but the pointer
    /// files (`current`, `previous`, `pending`), resumable downloads (`.download-<revision>`) and revision folders
    /// with a manifest.json, and at least one revision or download. Anything else in it (a file the store does not
    /// write, a folder without a manifest) makes it not the store's, and it is left alone.
    static func isStoreFolder(_ dir: URL) -> Bool {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue,
              let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return false }
        var models = 0
        for name in names where name != ".DS_Store" {
            var sub: ObjCBool = false
            let item = dir.appendingPathComponent(name)
            guard fm.fileExists(atPath: item.path, isDirectory: &sub) else { return false }
            if Self.pointers.contains(name) {
                if sub.boolValue { return false }
                continue
            }
            // SDK 4.1.1: the keys' current-build records
            if name == Self.keysFolder {
                if !sub.boolValue { return false }
                continue
            }
            guard sub.boolValue else { return false }
            if name.hasPrefix(".download-") {
                models += 1
                continue
            }
            guard fm.fileExists(atPath: item.appendingPathComponent(ModelManifest.fileName).path) else { return false }
            models += 1
        }
        return models > 0
    }

    func currentRevision(_ id: ModelID) -> String? { pointer(records(id), "current") }

    /// SDK 4.1.0: the tokens of every build on the device (each model id's revisions and
    /// downloads), whose reference packs a fetch keeps.
    /// Nil when a build's manifest is there and cannot be read now (a fetch then keeps every pack of other tokens), so
    /// an unreadable manifest is never skipped and its build's pack never deleted.
    func tokensOnDevice() -> Set<String>? {
        let fm = FileManager.default
        var out = Set<String>()
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: root.path, isDirectory: &isDir) else { return out }
        guard let names = try? fm.contentsOfDirectory(atPath: root.path) else { return nil }
        for name in names {
            let model = root.appendingPathComponent(name, isDirectory: true)
            guard fm.fileExists(atPath: model.path, isDirectory: &isDir), isDir.boolValue else { continue }
            guard let revs = try? fm.contentsOfDirectory(atPath: model.path) else { return nil }
            for rev in revs {
                // a revision is a folder; the pointers beside them (current, previous, pending) and other files are not
                guard fm.fileExists(atPath: model.appendingPathComponent(rev).path, isDirectory: &isDir), isDir.boolValue else { continue }
                let file = model.appendingPathComponent(rev, isDirectory: true).appendingPathComponent(ModelManifest.fileName)
                // unknown only while a manifest cannot be read now; one that reads and does not parse (another format, a
                // damaged file) names no tokens, so a leftover folder never stops step 6
                switch StorageSeam.read(file) {
                case .missing: continue
                case .unreadable(.refused): return nil
                case .unreadable(.damaged): continue
                case .value(let data):
                    if let m = try? ModelManifest.parse(data) { out.insert(m.tokensSHA256) }
                }
            }
        }
        return out
    }

    /// The current revision of a model the store holds, whatever its id. An install holds one model; should the
    /// store hold several, the first by its id is taken. (No file time is read to choose: the SDK's privacy
    /// manifest declares none for it.)
    func anyCurrentRevision() -> String? {
        for name in ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []).sorted() {
            if let revision = pointer(records(of: root.appendingPathComponent(name, isDirectory: true)), "current") { return revision }
        }
        return nil
    }
    func previousRevision(_ id: ModelID) -> String? { pointer(records(id), "previous") }

    func pendingRevision(_ id: ModelID) -> String? {
        guard let r = pointer(records(id), "pending"), FileManager.default.fileExists(atPath: base(id).appendingPathComponent(r).path) else { return nil }
        return r
    }

    /// SDK 4.1.1: the revision folder of `build` (a CDN revision) in the store when it is this
    /// device's finished install of it, whatever key's record names it: a first install of it verifies these files and
    /// asks its lease, and downloads nothing again.
    func installedRevision(_ id: ModelID, build: String) -> String? {
        let fm = FileManager.default
        for name in ((try? fm.contentsOfDirectory(atPath: base(id).path)) ?? []).sorted() where Self.safeName(name) {
            var isDir: ObjCBool = false
            let dir = base(id).appendingPathComponent(name)
            guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue,
                  (sourceRevision(id, revision: name) ?? name) == build, case .own(.installed) = standing(of: dir) else { continue }
            return name
        }
        return nil
    }

    /// The CDN revision a stored revision was downloaded from.
    func sourceRevision(_ id: ModelID, revision: String) -> String? {
        // unreadable is taken as not there here, because the worst it costs is one more update check
        (try? String(contentsOf: base(id).appendingPathComponent(revision).appendingPathComponent(".source"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Marks a staged, verified revision to become current at the next load.
    func markPending(_ id: ModelID, revision: String) throws(RecognizerError) {
        do {
            try StorageProtection.makeFolder(records(id))
            try Data(revision.utf8).write(to: records(id).appendingPathComponent("pending"), options: StorageProtection.atomic)
        } catch {
            throw .storageFailed("cannot mark \(revision) pending: \(error.localizedDescription)")
        }
    }

    /// Activates the pending revision, if any. Returns the new current revision.
    @discardableResult
    func activatePending(_ id: ModelID) throws(RecognizerError) -> String? {
        guard let r = pendingRevision(id) else { return nil }
        try activate(id, revision: r)
        return r
    }

    /// SDK 4.1.0: the pending revision becomes current only once its trial passed here, as the first
    /// step of the app's model open (44.3): its open, one warm chunk and the close under its lease, then the switch. At
    /// the app's open a trial makes no request: it runs only with the build's lease held, or kept and valid at the Core's
    /// clock; otherwise the build in use opens and the new build's lease is asked in the background between takes
    /// (`ModelUpdater.leaseLater`). The free checks come first (44.6 item 1: the files complete, no model open in the Core,
    /// no take), and a build held after a not-now past its lease waits out its hold. The outcome is the classifier's
    /// (`ModelUpdater.trialPending`): failed only for the Core's refusal of the device forms the trial installed in this
    /// process or a second death with the sentinel set (reported once, recorded, its files gone); anything else not now,
    /// the build in use serving. A pending folder whose files fail their verified hash or signature goes with no record
    /// (the next update downloads and installs it again); one that cannot be read now stays pending. Without a Client of
    /// this store (no Core to open it) it stays pending: it never becomes current untried.
    /// SDK 4.1.1: only this key's own pending build (its record is the Client's store's), and only
    /// while the config in force of this key names it: the pending build of another key, or one this key's config no
    /// longer names (or no config in force), stays pending and the build in use opens.
    func activatePendingAfterTrial(_ id: ModelID) async {
        guard let cloud = QuranLab.cloud, cloud.store.root.standardizedFileURL.path == root.standardizedFileURL.path,
              cloud.store.key == key else { return }
        // 44.4, Failed item 1: the sentinels a death left, before any other work of the update
        cloud.updater.sentinelsAtStart()
        guard let r = pendingRevision(id) else { return }
        let source = sourceRevision(id, revision: r) ?? r
        guard cloud.targetRevision(id) == source else { return }
        if trialHeld(id, build: source) { return }
        // a trial another process of the app runs now is left to it
        if let mark = trialMark(id), mark.build == source, mark.running, mark.underWayElsewhere(now: Date()) { return }
        let folder: ModelFolder
        do throws(RecognizerError) {
            folder = try ModelFolder.open(directory: base(id).appendingPathComponent(r), verifier: verifier, expecting: id)
        } catch {
            switch error {
            case .checksumMismatch, .signatureInvalid: dropPending(id, build: source)
            default: break
            }
            return
        }
        let home = currentRevision(id).flatMap { try? ModelFolder.open(directory: base(id).appendingPathComponent($0), verifier: verifier, expecting: id) }
        let context = TajweedModel.defaultContext(folder)
        // 44.6 item 1: the free checks before any lease: the context's files on disk, no model open in the Core (the build
        // in use's is never closed for a trial, 44.3) and so no take
        guard folder.isUsable(context: context), cloud.protected.openManifest == nil else { return }
        // 44.3: no request at the app's open. Nor a trial without the build in use's kept lease to come
        // back to (an install updated from 4.0.x keeps none yet): both are asked in the background between takes. Contract
        // 44.5 item 1 (1.23.3): a build in use that cannot be leased needs none (nothing to come back to)
        let protected = cloud.protected
        guard protected.keptLeaseValid(folder.manifest),
              home.map({ protected.keptLeaseUsable($0.manifest) || protected.cannotBeLeased($0.manifest) }) ?? true else {
            cloud.updater.leaseLater(folder.manifest, id: id, build: source, home: home?.manifest)
            return
        }
        let store = self
        _ = await cloud.updater.trialPending(folder, id: id, build: source, context: context, home: home?.manifest,
                                             commit: { () -> Bool in (try? store.activate(id, revision: r)) != nil })
    }

    /// SDK 4.1.0: how long a build waits after a not-now that came after its lease (none after one
    /// that met a take, 44.7): no trial of it, and no lease asked for it, meanwhile.
    static let trialHoldSeconds: TimeInterval = TimeInterval(UpdateOutcomes.holdSeconds)

    /// SDK 4.1.0: each model id's trial as this device stands with it (`models/trial-state.json`).
    private var trialMarkFile: JSONFile<[String: TrialMark]> { JSONFile(url: root.appendingPathComponent("trial-state.json")) }

    func trialMark(_ id: ModelID) -> TrialMark? { trialMarkFile.read().takingUnreadableAsMissing?[id.name] }

    func setTrialMark(_ id: ModelID, _ mark: TrialMark?) {
        let lock = TrialMarkLocks.lock(root)
        lock.lock()
        defer { lock.unlock() }
        var m = trialMarkFile.read().takingUnreadableAsMissing ?? [:]
        m[id.name] = mark
        if m.isEmpty { trialMarkFile.delete() } else { trialMarkFile.write(m) }
    }

    /// Whether `build`'s trial waits out a hold now. A hold read back that ends more than `trialHoldSeconds` ahead (a clock
    /// that moved back) ends at once (44.6 item 2, as 28.11 item 3 reads a hold; the cap is not
    /// `now < min(until, now + 21600)`, which is only `now < until`).
    func trialHeld(_ id: ModelID, build: String) -> Bool {
        guard let m = trialMark(id), m.build == build, let until = m.holdUntil else { return false }
        let now = Date().timeIntervalSince1970
        return now < until && until - now <= Self.trialHoldSeconds
    }

    /// 44.4, Failed item 1: the sentinel of `build`'s trial: set with `stage` (`open` just before the native open, `warm`
    /// before the warm chunk) and persisted, cleared (nil) after the close. A build's death count and hold stay with it;
    /// a mark of another build is replaced (the config named another build).
    func setSentinel(_ id: ModelID, build: String, stage: UpdateOutcomes.Stage?) {
        let lock = TrialMarkLocks.lock(root)
        lock.lock()
        defer { lock.unlock() }
        var m = trialMark(id).flatMap { $0.build == build ? $0 : nil } ?? TrialMark(build: build)
        let now = Date().timeIntervalSince1970
        // its start, kept across its stages: a trial is never under way longer than `TrialMark.maxSeconds`
        if stage != nil, !m.running || m.started == nil { m.started = now }
        m.running = stage != nil
        m.stage = stage?.rawValue
        // whose trial it is, and when it was last seen alive (each stage, and its beat between them)
        m.pid = stage == nil ? nil : ProcessInfo.processInfo.processIdentifier
        m.beat = stage == nil ? nil : now
        if stage == nil { m.started = nil }
        if stage != nil { LiveTrials.began(root, id) }
        setTrialMark(id, m)
        if stage == nil { LiveTrials.ended(root, id) }
        // the beat goes on while the trial runs, not only at each stage, so a trial whose open takes longer than the
        // minute another process allows a beat is never taken for a dead one
        if stage != nil { TrialBeats.start(self, id, build: build) }
    }

    /// The running trial's beat, set again now (`TrialBeats`), under the lock its sentinel is set with, and only while the
    /// record is still this process's trial of `build`, running and within `TrialMark.maxSeconds`; false otherwise (the
    /// beats stop).
    @discardableResult
    func beat(_ id: ModelID, build: String) -> Bool {
        let lock = TrialMarkLocks.lock(root)
        lock.lock()
        defer { lock.unlock() }
        let now = Date().timeIntervalSince1970
        guard LiveTrials.running(root, id.name), var m = trialMark(id), m.running, m.build == build,
              m.pid == ProcessInfo.processInfo.processIdentifier, now - (m.started ?? now) < TrialMark.maxSeconds else { return false }
        m.beat = now
        setTrialMark(id, m)
        return true
    }

    /// A trial that ended not now: its sentinel cleared, and with `holdSeconds` the build waits that long.
    func endTrial(_ id: ModelID, build: String, holdSeconds: Int) {
        let lock = TrialMarkLocks.lock(root)
        lock.lock()
        defer { lock.unlock() }
        var m = trialMark(id).flatMap { $0.build == build ? $0 : nil } ?? TrialMark(build: build)
        m.running = false
        m.stage = nil
        if holdSeconds > 0 { m.holdUntil = Date().timeIntervalSince1970 + TimeInterval(holdSeconds) }
        setTrialMark(id, m)
        LiveTrials.ended(root, id)
    }

    /// 44.4, Failed item 1: at a start, each sentinel found set (a trial of this process under way aside) adds one to its
    /// build's deaths and is cleared; the marks that died, with their count and stage.
    func deathsAtStart() -> [(ModelID, TrialMark)] {
        let lock = TrialMarkLocks.lock(root)
        lock.lock()
        defer { lock.unlock() }
        var all = trialMarkFile.read().takingUnreadableAsMissing ?? [:]
        var out: [(ModelID, TrialMark)] = []
        for (name, var m) in all where m.running && !LiveTrials.running(root, name) && !m.underWayElsewhere(now: Date()) {
            m.deaths += 1
            m.running = false
            out.append((ModelID(name, repository: "", folder: ""), m))
            m.stage = nil
            all[name] = m
        }
        if !out.isEmpty { trialMarkFile.write(all) }
        return out
    }

    /// The pending revision of `build`, its pointer and its folder, gone (a failed build; forms refused when not fresh; a
    /// folder that fails its verified hash). True for the call that dropped it (one at a time with `putInPlace`).
    @discardableResult
    func dropPending(_ id: ModelID, build: String) -> Bool {
        Self.ownership.lock()
        defer { Self.ownership.unlock() }
        let b = records(id)
        guard let r = pointer(b, "pending"), (sourceRevision(id, revision: r) ?? r) == build else { return false }
        try? FileManager.default.removeItem(at: b.appendingPathComponent("pending"))
        // SDK 4.1.1 (50.2 item 4): a folder another key's record names stays
        if r != pointer(b, "current"), r != pointer(b, "previous"), !namedByOthers(id, r) {
            try? FileManager.default.removeItem(at: base(id).appendingPathComponent(r))
        }
        return true
    }

    /// SDK 4.1.0: the failed-build record of each model id (`models/trial-failed.json`; a
    /// file, so never taken for a model id's folder): the build, the stage and code its trial ended with, the day, and
    /// when its report was sent. Kept until the config names another build; it never blocks a first install.
    private var trialFile: JSONFile<[String: FailedBuild]> { JSONFile(url: root.appendingPathComponent("trial-failed.json")) }

    func failedBuild(_ id: ModelID) -> FailedBuild? { trialFile.read().takingUnreadableAsMissing?[id.name] }

    /// The build (CDN revision) that failed its trial on this device, if any.
    func trialFailed(_ id: ModelID) -> String? { failedBuild(id)?.build }

    func setTrialFailed(_ id: ModelID, _ record: FailedBuild?) {
        var m = trialFile.read().takingUnreadableAsMissing ?? [:]
        m[id.name] = record
        if m.isEmpty { trialFile.delete() } else { trialFile.write(m) }
    }

    /// Tests: a record of `build` (none: the record goes).
    func setTrialFailed(_ id: ModelID, build: String?) {
        setTrialFailed(id, build.map { FailedBuild(build: $0, stage: "open", code: "trial:open:other", day: Day.string(), reported: nil) })
    }

    /// 44.4, Failed items 2 and 3: `build` recorded as failed with its code; true when its report is to be sent now (none
    /// was sent for it before).
    func recordFailed(_ id: ModelID, build: String, code: String) -> Bool {
        if let f = failedBuild(id), f.build == build, f.reported != nil { return false }
        let parts = code.split(separator: ":")
        let stage = parts.count > 1 ? String(parts[1]) : ""
        let today = Day.string()
        setTrialFailed(id, FailedBuild(build: build, stage: stage, code: code, day: today, reported: today))
        return true
    }

    /// Goes back to the previous revision (after the new one failed where it is used). The failed one is removed.
    func rollback(_ id: ModelID) throws(RecognizerError) {
        let b = records(id)
        guard let prev = pointer(b, "previous"), FileManager.default.fileExists(atPath: base(id).appendingPathComponent(prev).path) else {
            throw .modelMissing("no previous revision of \(id) to go back to")
        }
        let failed = pointer(b, "current")
        do {
            try Data(prev.utf8).write(to: b.appendingPathComponent("current"), options: StorageProtection.atomic)
            try? FileManager.default.removeItem(at: b.appendingPathComponent("previous"))
        } catch {
            throw .storageFailed("cannot roll back: \(error.localizedDescription)")
        }
        if let failed, failed != prev, !namedByOthers(id, failed) { try? FileManager.default.removeItem(at: base(id).appendingPathComponent(failed)) }
        prune(id)
    }
}

/// SDK 4.1.0: a build's trial as this device stands with it (`ModelStore.trialMark`).
struct TrialMark: Codable, Sendable, Equatable {
    var build: String
    /// The sentinel: set just before the trial's native open and cleared after its close; a process that died in between
    /// leaves it set, with the stage it died at (`open`, `warm`).
    var running = false
    var stage: String? = nil
    /// The build's deaths with the sentinel set (two make it failed); a passed trial or another build clears them.
    var deaths = 0
    /// After a not-now past the build's lease: no trial and no lease of it before this time (unix seconds).
    var holdUntil: Double?
    /// The process whose trial set the sentinel, and when it last set it (unix seconds).
    var pid: Int32? = nil
    var beat: Double? = nil
    /// When the trial began (unix seconds): past `maxSeconds` it is no longer under way, beat or not.
    var started: Double? = nil

    /// The longest a trial runs (its open, one warm chunk, its close): past it, a trial that still beats is hung.
    static let maxSeconds: Double = 120

    init(build: String) { self.build = build }

    /// The sentinel belongs to a trial another process of the app runs now (its pid alive, set in the
    /// last minute: a trial's open and warm chunk take seconds), as the promotion's sentinel is judged
    /// (`PromotionRun.underWayElsewhere`): no death, judged at a later start; being set is not enough.
    func underWayElsewhere(now: Date) -> Bool {
        guard running, let pid, pid != ProcessInfo.processInfo.processIdentifier, let beat,
              now.timeIntervalSince1970 - beat < 60, now.timeIntervalSince1970 - (started ?? beat) < Self.maxSeconds else { return false }
        return kill(pid, 0) == 0 || errno == EPERM
    }
}

/// SDK 4.1.0: the failed-build record of a model (`ModelStore.failedBuild`).
struct FailedBuild: Codable, Sendable, Equatable {
    var build: String
    /// Where its trial ended, and its report's code (`trial:<stage>:<code>`).
    var stage: String
    var code: String
    /// The UTC day it failed, and the day its report was sent (nil: none).
    var day: String
    var reported: String?
}

/// SDK 4.1.0: the trials this process runs now (their sentinel set by this process), by
/// store and model: a Client made meanwhile counts no death for them.
/// Each running trial's beat, set every `every` seconds (well within the minute `TrialMark` allows) until the trial ends,
/// and never past `TrialMark.maxSeconds` from its start (a hung trial stops beating, and another process may judge it).
enum TrialBeats {
    private static let running = Locked<Set<String>>([])
    static let every = Locked<TimeInterval>(20)

    static func start(_ store: ModelStore, _ id: ModelID, build: String) {
        let key = store.root.standardizedFileURL.path + "|" + id.name + "|" + build
        guard running.withLock({ $0.insert(key).inserted }) else { return }
        Task.detached(priority: .utility) {
            defer { running.withLock { _ = $0.remove(key) } }
            while true {
                try? await Task.sleep(nanoseconds: UInt64(every.withLock { $0 } * 1_000_000_000))
                if !store.beat(id, build: build) { return }
            }
        }
    }
}

/// One lock per models folder for its trial marks (`trial-state.json`): a sentinel's set, a trial's end and a beat never
/// write over each other.
enum TrialMarkLocks {
    private static let all = Locked<[String: NSRecursiveLock]>([:])
    static func lock(_ root: URL) -> NSRecursiveLock {
        all.withLock { (m: inout [String: NSRecursiveLock]) -> NSRecursiveLock in
            let k = root.standardizedFileURL.path
            if let l = m[k] { return l }
            let l = NSRecursiveLock()
            m[k] = l
            return l
        }
    }
}

enum LiveTrials {
    private static let running = Locked<Set<String>>([])
    private static func key(_ root: URL, _ name: String) -> String { root.standardizedFileURL.path + "|" + name }
    static func began(_ root: URL, _ id: ModelID) { running.withLock { _ = $0.insert(key(root, id.name)) } }
    static func ended(_ root: URL, _ id: ModelID) { running.withLock { _ = $0.remove(key(root, id.name)) } }
    static func running(_ root: URL, _ name: String) -> Bool { running.withLock { $0.contains(key(root, name)) } }
}
