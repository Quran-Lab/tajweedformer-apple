import Foundation
import QuranLabCore

/// SDK 4.1.0: where a Model's reference data comes from besides its build's own table: the pack the
/// signed config in force names (`configured` false: no config in force), the packs stored on the device, and the named
/// pack's bytes from the `models` hosts (nil where there is no Client).
struct PackSource: Sendable {
    let named: @Sendable () -> (configured: Bool, pack: ReferencePack?)
    let store: ReferencePacks
    // (untyped throws: an optional of a typed-throws function type needs iOS 18 / macOS 15 at run time)
    let get: (@Sendable (ReferencePack) async throws -> Data)?
    /// Contract 43.4.2 step 6 (1.23.2): the tokens of the builds on the device, whose packs a fetch keeps; nil when they
    /// could not all be read now (every pack of other tokens stays then).
    var deviceTokens: @Sendable () -> Set<String>? = { [] }

    /// The pack the config names, when it is for `tokens`.
    func named(for tokens: String) -> ReferencePack? {
        guard let p = named().pack, p.tokensSHA256 == tokens else { return nil }
        return p
    }
}

/// The reference data of one model build. Its own table (manifest role `reference`, encrypted like every model file in
/// SDK 4.0): downloaded only when the app asks, installed by the Core to this device's form, and read by the Core
/// (`qlc_reference_expected`, R3), never by the SDK. It is data: nothing in the SDK reads it for a take.
///
/// The Core reads it at the first call after the model opened (as SDK 3.x read its table on first use) and holds it
/// with the model. That first call needs the lease, as an open does: without one it is `needs_connection`, and the
/// next call tries again. A table the Core refused (a changed byte) is `reference_missing` until it is fetched again.
///
/// SDK 4.1.0: the whole reference data from the public signed pack (`PackSource`): `words`,
/// `crossAyah` and `names` read the pack in force with the open reader (`PackReader`, in the SDK's own code: no lease, no
/// key, offline), opened at the first of them with every section and kept with the model until it closes. `units` reads
/// the build's own table through the Core when it is on the device, else the pack (43.4.3, amended 2026-12-05).
final class ModelReference: ReferenceTable, @unchecked Sendable {
    private let lock = NSLock()
    private let folder: ModelFolder
    /// The build's own table, when it ships one.
    private let file: ModelManifest.File?
    private var fetched: Bool
    /// Brings the file onto the device (downloaded, verified, installed by the Core); nil where there is no Client.
    // (untyped throws: an optional of a typed-throws function type needs iOS 18 / macOS 15 at run time)
    private let download: (@Sendable (ModelFolder, ModelManifest.File) async throws -> Void)?
    /// SDK 4.0.2: the context the Model's engine runs (else the default one), which the model opens with again when
    /// the table's install closed it.
    private let context: @Sendable () -> String
    /// SDK 4.1.0: the pack, and the reader of the pack in force once a call opened it.
    private let packs: PackSource
    private var reader: PackReader?
    /// The model's tokens: the `tokens_sha256` of the build's signed manifest. A pack is only ever used with a model whose
    /// tokens it names.
    private let tokens: String

    init(folder: ModelFolder, file: ModelManifest.File?, download: (@Sendable (ModelFolder, ModelManifest.File) async throws -> Void)?,
         context: (@Sendable () -> String)? = nil, packs: PackSource? = nil) {
        self.folder = folder
        self.file = file
        self.download = download
        let fallback = folder.manifest.defaultContext
        self.context = context ?? { fallback }
        // with none given (a test's table), no pack: the build's own table only
        self.packs = packs ?? PackSource(named: { () -> (configured: Bool, pack: ReferencePack?) in (false, nil) },
                                         store: ReferencePacks(storage: folder.directory.appendingPathComponent(".no-packs")), get: nil)
        tokens = folder.manifest.tokensSHA256
        fetched = file.map { ModelInstaller.present($0, in: folder.directory) } ?? false
    }

    /// The error of a table that cannot be read, with the place it failed in `errorCode` (24.3): `not_fetched` (no
    /// fetch() yet), `not_open` (the model could not be opened to read it), `core_file` (the Core refused the file),
    /// `core_read` (another failure of the Core's read), `download` (fetch() brought no file).
    static func missing(_ errorCode: String, _ detail: String? = nil) -> TajweedError {
        TajweedError(.referenceMissing, detail.map { ["detail": $0] } ?? [:],
                     cause: ErrorCause(stage: "verify", reason: "missing", errorCode: errorCode))
    }

    /// Whether the build's own table is on the device.
    private var ownFetched: Bool {
        lock.lock()
        defer { lock.unlock() }
        return file != nil && fetched
    }

    /// 43.4.1: the named pack (of the model's tokens) is stored; or no config is in force and a stored pack has the
    /// model's tokens; or the build's own table is on the device; a build without one: a stored pack of its tokens.
    /// Contract 43.4.1 (1.23.2): the pack in force for the model is stored (the named pack when it names the model's
    /// tokens, else a stored pack with them), or the config names no pack and the build's own table is on the device; so
    /// `isDownloaded` and `fetch()` agree.
    var isDownloaded: Bool {
        if storedPack != nil { return true }
        return packs.named().pack == nil && ownFetched
    }

    private func setFetched(_ v: Bool) {
        lock.lock()
        fetched = v
        lock.unlock()
    }

    /// 43.4.2: the named pack, fetched once per install (nothing asked when it is stored); with no pack named, nothing
    /// when a pack of the model's tokens is stored, else the build's own table, as before.
    func fetch() async throws(TajweedError) {
        if let p = packs.named().pack {
            // 43.4.2 (1.23.2): a pack of other tokens (another build's, pending under section 44) fetches nothing: a stored
            // pack of the model's tokens is in force, else pack_mismatch
            guard p.tokensSHA256 == tokens else {
                if packs.store.stored(tokens: tokens) != nil { return }
                throw TajweedError(.referenceMissing, ["detail": "the reference pack the config names is for other tokens than this model's"],
                                   cause: ErrorCause(stage: "verify", reason: "incompatible", errorCode: "pack_mismatch"))
            }
            // a stored pack is judged by its SHA-256 in the store's fetch, not by its size here
            guard let get = packs.get else {
                if packs.store.stored(p) != nil { return }
                throw TajweedError(.referenceMissing, ["detail": "there is no Client to fetch the reference pack through"],
                                   cause: ErrorCause(stage: "verify", reason: "missing", errorCode: "pack_download"))
            }
            let store = packs.store
            let keep = packs.deviceTokens()
            // one pack fetch at a time per install, whichever pack (with one per pack, two packs fetched at once would
            // remove each other)
            try await PackFetches.run(store: store.root.standardizedFileURL.path, pack: p.sha256) { () async throws(TajweedError) in
                try await store.fetch(p, keepTokens: keep) { () async throws(TajweedError) -> Data in
                    do {
                        return try await get(p)
                    } catch let e as ReferencePacks.WrongLength {
                        throw ReferencePacks.wrongLength(status: e.status, length: e.length, gzSize: p.gzSize)
                    } catch let e as CloudError {
                        throw Self.packDownload(ErrorCause.of(e.recognizerError, stage: "download"), "\(e)")
                    } catch let e as RecognizerError {
                        throw Self.packDownload(ErrorCause.of(e, stage: "download"), "\(e)")
                    } catch {
                        throw Self.packDownload(ErrorCause(stage: "download", reason: "aborted"), "\(error)")
                    }
                }
            }
            return
        }
        // no pack named for the model: a stored pack of its tokens is the pack in force (1.23.2: isDownloaded says so), and
        // nothing is asked; else the build's own table, as before
        if packs.store.stored(tokens: tokens) != nil { return }
        if file != nil { return try await fetchOwn() }
        throw TajweedError(.referenceMissing, ["detail": "no reference pack is named or stored for this model"],
                           cause: ErrorCause(stage: "verify", reason: "missing", errorCode: "pack_mismatch"))
    }

    /// 43.7: `pack_download` with the failure's stage, reason and status.
    static func packDownload(_ c: ErrorCause, _ detail: String) -> TajweedError {
        var cause = c
        cause.errorCode = "pack_download"
        return TajweedError(.referenceMissing, ["detail": "the reference pack was not downloaded: \(detail)"], cause: cause)
    }

    /// The build's own table brought onto the device (as before SDK 4.1.0).
    private func fetchOwn() async throws(TajweedError) {
        guard let file else { return }
        if ownFetched { return }
        if ModelInstaller.present(file, in: folder.directory) {
            setFetched(true)
            return
        }
        guard let download else { throw Self.missing("download", "there is no Client to fetch it through") }
        do {
            try await download(folder, file)
        } catch RecognizerError.sessionActive {
            // SDK 4.1.1: a take on this model outlasted the call's wait for it (`ModelUpdater.appTakeWait`, contract 44.7
            // item 3): the table is a file the open model reads, so it is installed between takes. Downloaded, it stays
            // for the next fetch(), which installs it at once when no take runs. Not a download's failure: to 4.1.0 this
            // was `download_failed` (download, other) saying to wait for the network, and an app recording without a
            // pause got it on every try (4.0.x waited 30 s, 4.1.0 10 s).
            throw TajweedError(.sessionOpen, ["detail": "a take is running on this model; its reference table is installed between takes: call fetch() again when the take has ended"],
                               cause: ErrorCause(stage: "session", reason: "other"))
        } catch RecognizerError.cancelled {
            throw TajweedError(.cancelled)
        } catch let e as RecognizerError {
            // SDK 4.0.2: the download's or the lease's own failure, by contract 24.4 (`needs_connection` when no
            // request got an answer, else `download_failed`), with its cause; 4.0.1 said reference_missing with none
            throw TajweedClient.modelCallError(ErrorCause.of(e, stage: "download"), onDevice: .nothing, error: e)
        } catch let e as TajweedError {
            throw e
        } catch {
            throw TajweedError(.downloadFailed, ["detail": "\(error)"],
                               cause: ErrorCause(stage: "download", reason: "other"))
        }
        guard ModelInstaller.present(file, in: folder.directory) else {
            throw Self.missing("download", "the file is not on the device")
        }
        setFetched(true)
        // SDK 4.0.2: the table's install closes the open model when the model reads that file (the Core refuses the
        // install while it is open), and nothing opened it again, so units() after fetch() found no model on a first
        // launch. When nothing is open now, this folder's model opens again (off the caller's thread), with the
        // context its engine runs. The app holds the Model, so a model it holds stays open (4.0.1). A failure here is
        // not the fetch's: units() opens it then, or says why.
        if let runtime = ProtectedRuntime.current.withLock({ $0 }), runtime.openFolder == nil {
            let f = folder, ctx = context()
            // this reopen ends an update's window first, as every other open
            await runtime.endWindows(for: f.manifest)
            // SDK 4.0.3: a wait for another Client's take on the Core's model suspends here; the open never blocks
            await runtime.awaitOpenable(f, context: ctx)
            await Task.detached(priority: .userInitiated) {
                ProtectedRuntime.$asyncWaited.withValue(true) { _ = try? runtime.openModel(f, context: ctx) }
            }.value
        }
    }

    /// 43.7: a surah or ayah the Quran does not have.
    static func check(_ surah: Int, _ ayah: Int) throws(TajweedError) {
        guard (1...114).contains(surah) else { throw .argument("surah \(surah) is not 1 to 114") }
        let count = QuranIndex.ayahs[surah - 1]
        guard (1...count).contains(ayah) else { throw .argument("ayah \(ayah) is not 1 to \(count) of surah \(surah)") }
    }

    /// 43.4.1: the pack in force: the named one when it is stored, else the stored pack of the model's tokens (stored
    /// against a signed config, trusted offline and while a newly named pack is not fetched yet). Its errors are 43.7's.
    private func packFile() throws(TajweedError) -> URL {
        if let f = storedPack { return f }
        if let p = packs.named().pack {
            guard p.tokensSHA256 == tokens else {
                throw TajweedError(.referenceMissing, ["detail": "the reference pack the config names is for other tokens than this model's"],
                                   cause: ErrorCause(stage: "verify", reason: "incompatible", errorCode: "pack_mismatch"))
            }
            throw TajweedError(.referenceMissing, ["detail": "the reference pack is not fetched yet: call fetch()"],
                               cause: ErrorCause(stage: "verify", reason: "missing", errorCode: "pack_download"))
        }
        throw TajweedError(.referenceMissing, ["detail": "no reference pack is named or stored for this model"],
                           cause: ErrorCause(stage: "verify", reason: "missing", errorCode: "pack_mismatch"))
    }

    /// The pack in force's table when one is stored (no error is made: every error the SDK makes is reported).
    private var storedPack: URL? {
        if let p = packs.named(for: tokens), let f = packs.store.stored(p) { return f }
        return packs.store.stored(tokens: tokens)
    }

    /// 43.4.3: the pack in force, read by the open reader: opened at the first call with every section (`all`) for words,
    /// crossAyah and names, or with the units and words only for a units() that reads the pack, and kept with the model
    /// until it closes (`close`); later calls are lookups.
    private func packReader(all: Bool) throws(TajweedError) -> PackReader {
        lock.lock()
        if let r = reader, r.all || !all {
            lock.unlock()
            return r
        }
        lock.unlock()
        let file = try packFile()
        // a table that cannot be read now is a storage condition, not a table the reader refused
        if let e = ReferencePacks.unreadable(file) { throw e }
        let r: PackReader
        do throws(TajweedError) {
            r = try PackReader(file: file, all: all)
        } catch {
            // a stored table the reader refuses goes, so the next fetch() brings it again
            try? FileManager.default.removeItem(at: file)
            throw error
        }
        guard r.tokensSHA256 == tokens else {
            throw TajweedError(.referenceMissing, ["detail": "the reference pack's table names other tokens than this model's"],
                               cause: ErrorCause(stage: "verify", reason: "incompatible", errorCode: "pack_mismatch"))
        }
        lock.lock()
        defer { lock.unlock() }
        if let kept = reader, kept.all || !all { return kept }
        reader = r
        return r
    }

    /// The model closed: the pack's reader goes with it.
    func close() {
        lock.lock()
        reader = nil
        lock.unlock()
    }

    /// 43.5.1: the ayah's words, from the pack in force.
    func words(surah: Int, ayah: Int) throws(TajweedError) -> [TajweedReferenceWord] {
        try Self.check(surah, ayah)
        guard let w = try packReader(all: true).words(surah: surah, ayah: ayah) else { throw Self.noRecord(surah, ayah) }
        return w
    }

    /// 43.5.2: the forms read in wasl across the ayah's boundaries, from the pack in force.
    func crossAyah(surah: Int, ayah: Int) throws(TajweedError) -> TajweedReferenceCrossAyah {
        try Self.check(surah, ayah)
        guard let c = try packReader(all: true).crossAyah(surah: surah, ayah: ayah) else { throw Self.noRecord(surah, ayah) }
        return c
    }

    /// 43.5.3: the wajh names, in id order, from the pack in force.
    func names() throws(TajweedError) -> [String] { try packReader(all: true).names() }

    /// The pack has no record of an ayah the Quran has: the reader's table is not the whole one.
    static func noRecord(_ surah: Int, _ ayah: Int) -> TajweedError {
        TajweedError(.referenceMissing, ["detail": "the reference pack has no record of \(surah):\(ayah)"],
                     cause: ErrorCause(stage: "verify", reason: "invalid", errorCode: "pack_mismatch"))
    }

    func units(surah: Int, ayah: Int) throws(TajweedError) -> (units: [Int], wordStarts: [Int]) {
        // 43.4.3 (amended 2026-12-05): with the build's own table not on the device, the pack in force when it names the
        // model's tokens; the build's own errors otherwise, as before
        guard let file, ownFetched else {
            if storedPack == nil, file != nil { throw Self.missing("not_fetched") }
            try Self.check(surah, ayah)
            guard let u = try packReader(all: false).units(surah: surah, ayah: ayah) else { throw Self.noRecord(surah, ayah) }
            return u
        }
        try Self.check(surah, ayah)
        guard let runtime = ProtectedRuntime.current.withLock({ $0 }) else {
            throw Self.missing("not_open", "the model is not open")
        }
        var open = runtime.openModel(of: folder)
        // an open here asks an update's window to end between its files (it cannot wait for it)
        if open == nil { runtime.endWindowsNow(for: folder.manifest) }
        if open == nil, runtime.openFolder == nil {
            // SDK 4.0.2: nothing is open (an install closed this model, and fetch() could not open it again): it opens
            // here. Never while another folder or context is open: closing that one would fail a take running on it
            do throws(RecognizerError) {
                open = try runtime.openModel(folder, context: context())
            } catch {
                if case .offline(let why) = error, why.hasPrefix("needs_connection") {
                    // the model is on the device: what it needs is the lease (24.13)
                    throw TajweedError(.needsConnection, ["detail": "the model opens with the lease (\(why))"],
                                       cause: ErrorCause.of(error, stage: "model_open"), onDevice: .complete)
                }
                throw Self.missing("not_open", "the model could not be opened (\(error))")
            }
        }
        // SDK 4.0.3: this folder's model opened between the two reads above (fetch()'s reopen or a take's open, a moment
        // after an install closed it): the table reads through it. Without this, units() said not_open while the model
        // was open
        if open == nil { open = runtime.openModel(of: folder) }
        guard let model = open else { throw Self.missing("not_open", "the model is not open") }
        switch model.reference(surah: surah, ayah: ayah) {
        case .success(let r):
            return r
        case .failure(let e):
            switch e.status {
            case QLC_E_ARG:
                throw .argument("ayah \(ayah) of surah \(surah) is not in the reference data")
            case QLC_E_NEEDS_CONNECTION, QLC_E_LEASE:
                // the first read needs the lease, as an open does; the next call tries again
                // the model is on the device: what it needs is the lease (24.13)
                throw TajweedError(.needsConnection, ["detail": "the reference data is read with the lease (\(e.detail))"],
                                   cause: ErrorCause(stage: "lease", reason: "network", errorCode: CoreFailure.statusName(Int(e.status))),
                                   onDevice: .complete)
            case QLC_E_FILE:
                // not installed, or refused by its tags or its signed SHA-256: fetched again from the start
                if e.detail != 0 { try? FileManager.default.removeItem(at: folder.directory.appendingPathComponent(file.localPath + ".qld")) }
                setFetched(false)
                throw Self.missing("core_file", "the Core could not read the reference data (\(e.detail))")
            default:
                throw Self.missing("core_read", "the Core could not read the reference data (\(e.status), \(e.detail))")
            }
        }
    }
}
