internal import CTajweedReference
import CryptoKit
import Foundation

/// SDK 4.1.0: the reference data's pack the signed config names (`reference`): the plain table
/// (`sha256`, `size`), the gzip served at `path` on every `models` host (`gz_sha256`, `gz_size`) and the tokens.txt its
/// ids refer to. Used only when every field is present and well formed; otherwise the config names no pack.
struct ReferencePack: Sendable, Equatable {
    let riwaya: String
    let path: String
    let sha256: String
    let size: Int64
    let gzSHA256: String
    let gzSize: Int64
    let tokensSHA256: String

    /// 43.3: `size` and `gz_size` are 1 to 64 MiB.
    static let maxSize: Int64 = 64 << 20

    init?(_ value: JSONValue?) {
        guard let o = value?.object, let riwaya = o["riwaya"]?.string, riwaya == "hafs",
              let sha = o["sha256"]?.string, Self.hex64(sha), let gz = o["gz_sha256"]?.string, Self.hex64(gz),
              let tokens = o["tokens_sha256"]?.string, Self.hex64(tokens),
              let size = Self.integer(o["size"]), let gzSize = Self.integer(o["gz_size"]),
              let path = o["path"]?.string, path == "/reference/\(riwaya)/\(sha)/expected_tj3.zfx.gz" else { return nil }
        self.init(riwaya: riwaya, path: path, sha256: sha, size: size, gzSHA256: gz, gzSize: gzSize, tokensSHA256: tokens)
    }

    init(riwaya: String, path: String, sha256: String, size: Int64, gzSHA256: String, gzSize: Int64, tokensSHA256: String) {
        self.riwaya = riwaya
        self.path = path
        self.sha256 = sha256
        self.size = size
        self.gzSHA256 = gzSHA256
        self.gzSize = gzSize
        self.tokensSHA256 = tokensSHA256
    }

    /// 64 lowercase hex digits.
    static func hex64(_ s: String) -> Bool { s.utf8.count == 64 && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } }

    /// An integer from 1 to 64 MiB (a JSON number with no fraction).
    static func integer(_ v: JSONValue?) -> Int64? {
        guard let n = v?.number, n.rounded() == n, n >= 1, n <= Double(maxSize) else { return nil }
        return Int64(n)
    }
}

/// SDK 4.1.0: the packs stored on this device, beside the model folders, not inside them
/// (`<storage>/reference/<riwaya>/<sha256>/expected_tj3.zfx`): every build of every model of the install uses the one
/// copy, and nothing that removes models (`removeModels()`, an eviction of builds) touches them. A stored pack was checked
/// against a signed config when it was stored, so it stays trusted offline.
struct ReferencePacks: Sendable {
    let root: URL

    init(storage: URL) { root = storage.appendingPathComponent("reference", isDirectory: true) }

    static let fileName = "expected_tj3.zfx"

    func file(_ riwaya: String, _ sha256: String) -> URL {
        root.appendingPathComponent(riwaya, isDirectory: true).appendingPathComponent(sha256, isDirectory: true).appendingPathComponent(Self.fileName)
    }

    /// The pack's plain table when it is stored (its size the pack's).
    func stored(_ p: ReferencePack) -> URL? {
        let f = file(p.riwaya, p.sha256)
        let size = (try? f.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map(Int64.init)
        return size == p.size ? f : nil
    }

    /// A stored pack of `riwaya` whose table's header names `tokens` (header bytes 72 to 103, the SHA-256 of tokens.txt).
    func stored(tokens: String, riwaya: String = "hafs") -> URL? {
        let dir = root.appendingPathComponent(riwaya, isDirectory: true)
        for name in ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted() where ReferencePack.hex64(name) {
            let f = dir.appendingPathComponent(name).appendingPathComponent(Self.fileName)
            if Self.tokens(of: f) == tokens { return f }
        }
        return nil
    }

    /// The tokens a stored table names in its header, hex; nil when it cannot be read.
    static func tokens(of file: URL) -> String? {
        guard let h = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? h.close() }
        guard let head = try? h.read(upToCount: 104), head.count == 104 else { return nil }
        return head.subdata(in: 72..<104).map { String(format: "%02x", $0) }.joined()
    }

    /// 43.4.2: the named pack fetched once: its gzip from the `models` hosts (`get`: the bytes of one host's answer that
    /// are the pack's, or the failure), its `gz_size` and `gz_sha256`, inflated to `size` and `sha256`, taken by the open
    /// reader with all its sections and naming `tokens_sha256`, then written atomically (a temporary file renamed in the
    /// same folder); every other pack of the riwaya goes. With the pack stored already nothing is asked. A failure stores
    /// nothing and leaves the pack in force as it was.
    /// A stored pack whose bytes are not the named table's (judged by its SHA-256 here, not its size
    /// alone) is fetched again.
    /// `keepTokens` (43.4.2 step 6, 1.23.2): the tokens of the builds still on the device, whose packs stay; nil when they
    /// could not all be read now: then every pack of other tokens stays.
    func fetch(_ p: ReferencePack, keepTokens: Set<String>? = [], get: @Sendable () async throws(TajweedError) -> Data) async throws(TajweedError) {
        if let f = stored(p) {
            if let d = try? ModelManifest.digest(f), d.0 == p.size, d.1 == p.sha256 { return }
            // unreadable now (locked): not judged here; the read says so
            if (try? FileHandle(forReadingFrom: f)) == nil { return }
            try? FileManager.default.removeItem(at: f)
        }
        let gz = try await get()
        // 43.7 (1.23.4): bytes of another length are a failed download (pack_download, http), never a mismatch; only
        // bytes of the right length that fail their hash are
        guard Int64(gz.count) == p.gzSize else { throw Self.wrongLength(status: nil, length: Int64(gz.count), gzSize: p.gzSize) }
        guard Self.sha256(gz) == p.gzSHA256 else {
            throw Self.mismatch("hash", "the pack's bytes are not the ones the config names (gz_sha256)")
        }
        let final = file(p.riwaya, p.sha256)
        let dir = final.deletingLastPathComponent()
        let fm = FileManager.default
        // the folders and the table readable from the first unlock on, also while the phone is
        // locked (the app's own class could be complete), as every file the SDK keeps
        do {
            try StorageProtection.makeFolder(root)
            try StorageProtection.makeFolder(dir.deletingLastPathComponent())
            try StorageProtection.makeFolder(dir)
        } catch {
            throw Self.storage(error)
        }
        let tag = UUID().uuidString
        let gzFile = dir.appendingPathComponent(".pack-\(tag).gz"), tmp = dir.appendingPathComponent(".pack-\(tag)")
        defer {
            try? fm.removeItem(at: gzFile)
            try? fm.removeItem(at: tmp)
        }
        do { try gz.write(to: gzFile, options: StorageProtection.atomic) } catch { throw Self.storage(error) }
        let out: Gzip.Output
        do throws(RecognizerError) { out = try Gzip.inflate(gzFile, to: tmp) } catch {
            if case .storageFailed(let why) = error { throw Self.storageWhy(why) }
            throw Self.mismatch("hash", "the pack's gzip does not inflate: \(error)")
        }
        guard out.size == p.size, out.sha256 == p.sha256 else {
            throw Self.mismatch("hash", "the inflated pack is not the table the config names (size, sha256)")
        }
        // 43.4.2 step 4: the open reader takes it with every section, and its header names the config's tokens
        let named = try PackReader(file: tmp, all: true).tokensSHA256
        guard named == p.tokensSHA256 else {
            throw TajweedError(.referenceMissing, ["detail": "the pack's table names other tokens than the config's"],
                               cause: ErrorCause(stage: "verify", reason: "incompatible", errorCode: "pack_mismatch"))
        }
        StorageProtection.set(tmp)
        do {
            try? fm.removeItem(at: final)
            try fm.moveItem(at: tmp, to: final)
        } catch {
            throw Self.storage(error)
        }
        // 43.4.2 step 6 (1.23.2): every other pack of the riwaya goes, but a pack of other tokens that a build still on the
        // device names (the build in use's while a new build of other tokens is pending, section 44). A pack of the same
        // tokens is superseded
        let riwayaDir = dir.deletingLastPathComponent()
        for name in (try? fm.contentsOfDirectory(atPath: riwayaDir.path)) ?? [] where name != p.sha256 && ReferencePack.hex64(name) {
            let other = riwayaDir.appendingPathComponent(name)
            let table = other.appendingPathComponent(Self.fileName)
            // a pack whose table cannot be read now is kept (its tokens are not known: it may be the build in use's);
            // only a folder with no table goes, never one on a read error
            guard let t = Self.tokens(of: table) else {
                if !fm.fileExists(atPath: table.path) { try? fm.removeItem(at: other) }
                continue
            }
            if t != p.tokensSHA256, keepTokens.map({ $0.contains(t) }) ?? true { continue }
            try? fm.removeItem(at: other)
        }
        ModelStore.excludeFromBackup(root)
    }

    /// A stored table that cannot be read now (on an iPhone, a class the device's lock takes away)
    /// is a storage condition, never a table the reader refused.
    static func unreadable(_ file: URL) -> TajweedError? {
        guard (try? FileHandle(forReadingFrom: file)) == nil else { return nil }
        return TajweedError(.referenceMissing, ["detail": "the reference pack cannot be read now"],
                            cause: ErrorCause(stage: "storage", reason: "unavailable", errorCode: "pack_unreadable"))
    }

    /// 43.2: the pack's gzip from `hosts` in their order, one request each with no hedge and
    /// counted as no model file: the first host whose answer is the pack's bytes (`check`) gives them; any other answer
    /// (a 404 with or without a JSON body included: a standby may not hold it yet) or no answer asks the next. With none
    /// of them the bytes a host gave that did not check (the caller's pack_mismatch), else the last failure.
    /// Contract 1.23.4 (43.7): a 2xx answer that is the right length (`gzSize`) but fails `check` is kept as the bytes
    /// that did not check (pack_mismatch, download, hash); a 2xx of another length (a host that served another object, a
    /// captive portal) is a failed answer, `WrongLength` (pack_download, download, http, its status), nothing of it kept,
    /// no security signal. Either asks the next host.
    static func download(hosts: [URL], path: String, gzSize: Int64, check: (Data) -> Bool,
                         send: (URLRequest) async throws(CloudError) -> HTTPClient.Response) async throws -> Data {
        var last: any Error = CloudError.offline("no model host")
        var wrong: Data?
        for host in hosts {
            guard var c = URLComponents(url: host, resolvingAgainstBaseURL: false) else { continue }
            c.path = path
            c.query = nil
            guard let url = c.url else { continue }
            var r = URLRequest(url: url)
            r.timeoutInterval = 60
            do throws(CloudError) {
                let a = try await send(r)
                if (200..<300).contains(a.status) {
                    if Int64(a.body.count) == gzSize {
                        if check(a.body) { return a.body }
                        wrong = a.body
                        last = CloudError.invalid("not the pack's bytes")
                    } else {
                        last = WrongLength(status: a.status, length: Int64(a.body.count))
                    }
                } else {
                    last = HTTPClient.failure(status: a.status, body: a.body)
                }
            } catch {
                last = error
            }
        }
        if let wrong { return wrong }
        throw last
    }

    /// Contract 1.23.4 (43.7): a 2xx answer of another length than the pack's `gz_size`.
    struct WrongLength: Error, Sendable, Equatable {
        let status: Int
        let length: Int64
    }

    /// 43.7 (1.23.4): `pack_download` for a 2xx of another length than `gz_size`: `download`, `http`, its status.
    static func wrongLength(status: Int?, length: Int64, gzSize: Int64) -> TajweedError {
        TajweedError(.referenceMissing, ["detail": "the answer was \(length) bytes, not the pack's \(gzSize)"],
                     cause: ErrorCause(stage: "download", reason: "http", httpStatus: status, errorCode: "pack_download"))
    }

    static func sha256(_ d: Data) -> String { SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }

    /// 43.7: `pack_mismatch` with its stage and reason.
    static func mismatch(_ reason: String, _ detail: String, stage: String = "download") -> TajweedError {
        TajweedError(.referenceMissing, ["detail": detail], cause: ErrorCause(stage: stage, reason: reason, errorCode: "pack_mismatch"))
    }

    /// 43.7: a pack that could not be written: `pack_download` at `download` with the reason `storage`.
    static func storage(_ error: any Error) -> TajweedError { storageWhy(error.localizedDescription) }

    static func storageWhy(_ why: String) -> TajweedError {
        TajweedError(.referenceMissing, ["detail": "the pack could not be stored: \(why)"],
                     cause: ErrorCause(stage: "download", reason: "storage", errorCode: "pack_download"))
    }
}

/// SDK 4.1.0: a stored pack opened with the open reader (`zf_tajweed_reference_*`, API version 5, in the
/// SDK's own code): immutable once open and shared by any number of threads, kept with the model until it closes. With
/// `all` it keeps and checks every section (about 9 MB for the Quran); without it the units and words only (4.3 MB).
final class PackReader: @unchecked Sendable {
    private let handle: OpaquePointer
    let all: Bool

    init(file: URL, all: Bool) throws(TajweedError) {
        var error: UnsafePointer<CChar>?
        guard let h = tfa_reference_open_with(file.path, all ? UInt32(ZF_TAJWEED_REFERENCE_ALL) : 0, &error) else {
            let why = error.map { String(cString: $0) } ?? "refused"
            throw TajweedError(.referenceMissing, ["detail": "the open reader refused the pack: \(why)"],
                               cause: ErrorCause(stage: "verify", reason: "invalid", errorCode: "pack_mismatch"))
        }
        handle = h
        self.all = all
    }

    deinit { tfa_reference_close(handle) }

    /// The SHA-256 of the tokens.txt the table's ids refer to, hex.
    var tokensSHA256: String {
        guard let p = tfa_reference_tokens_sha256(handle) else { return "" }
        return (0..<32).map { String(format: "%02x", p[$0]) }.joined()
    }

    /// An ayah's units with the word bars between words, and the index of each word's first unit; nil for an ayah the
    /// table does not have.
    func units(surah: Int, ayah: Int) -> (units: [Int], wordStarts: [Int])? {
        guard let (u, w, nWords) = raw(surah, ayah) else { return nil }
        var starts: [Int] = []
        for i in u.indices where starts.count < nWords && w[i] == starts.count { starts.append(i) }
        return (u, starts)
    }

    private func raw(_ surah: Int, _ ayah: Int) -> (units: [Int], words: [Int], count: Int)? {
        var up: UnsafePointer<Int32>?
        var wp: UnsafePointer<Int32>?
        var nWords: Int32 = 0
        let n = tfa_reference_units(handle, Int32(surah), Int32(ayah), &up, &wp, &nWords)
        guard n >= 0, let up, let wp else { return nil }
        let count = Int(n)
        return ((0..<count).map { Int(up[$0]) }, (0..<count).map { Int(wp[$0]) }, Int(nWords))
    }

    /// 43.5.1: an ayah's words (a table opened with every section); nil for an ayah the table does not have.
    func words(surah: Int, ayah: Int) -> [TajweedReferenceWord]? {
        guard all, let (u, w, nWords) = raw(surah, ayah) else { return nil }
        let s = Int32(surah), a = Int32(ayah)
        var fp: UnsafePointer<UInt16>?
        guard tfa_reference_unit_flags(handle, s, a, &fp) == Int32(u.count), let fp else { return nil }
        let mc = tfa_reference_madd(handle, s, a, nil, 0)
        guard mc >= 0 else { return nil }
        var madds = [ZfTajweedReferenceMadd](repeating: ZfTajweedReferenceMadd(), count: Int(mc))
        if mc > 0 { guard tfa_reference_madd(handle, s, a, &madds, mc) == mc else { return nil } }
        var out: [TajweedReferenceWord] = []
        for word in 0..<nWords {
            var at = u.indices.filter { w[$0] == word }
            // the bar after every word but the last belongs to it
            if word < nWords - 1, let last = at.last, u[last] == 1 { at.removeLast() }
            guard let offset = at.first else { return nil }
            let flags = at.map { (i: Int) -> TajweedReferenceUnitFlags in
                let f = UInt32(fp[i])
                return TajweedReferenceUnitFlags(geminate: f & 0x1 != 0, qalqalahSite: f & 0x2 != 0, qalqalah: Int((f >> 2) & 3),
                                                 ghunna: Int((f >> 4) & 7), tafkheem: Int((f >> 7) & 3))
            }
            var madd: [TajweedReferenceMadd] = []
            for m in madds where at.contains(Int(m.unit)) {
                guard let cls = Self.maddClass(Int(m.cls)) else { return nil }
                madd.append(TajweedReferenceMadd(unit: Int(m.unit) - offset, maddClass: cls, kind: m.kind == 1 ? .free : .fixed,
                                                 allowed: Self.counts(UInt32(m.allowed)), accepted: Self.counts(UInt32(m.accepted)),
                                                 canonical: Int(m.canonical), maddLetter: m.madd_letter != 0))
            }
            var stop: Int32 = 0
            let k = tfa_reference_word_forms(handle, s, a, Int32(word), &stop)
            guard k >= 0 else { return nil }
            var forms: [TajweedReferenceForm] = []
            for i in 0..<k {
                guard let f = form(s, a, Int32(word), i) else { return nil }
                forms.append(f)
            }
            out.append(TajweedReferenceWord(index: word, offset: offset, units: at.map { u[$0] }, flags: flags, madd: madd, forms: forms,
                                            stoppableAfter: stop != 0))
        }
        return out
    }

    private func form(_ s: Int32, _ a: Int32, _ word: Int32, _ i: Int32) -> TajweedReferenceForm? {
        var x = ZfTajweedReferenceForm()
        guard tfa_reference_form(handle, s, a, word, i, &x) == 0, let mode = Self.mode(Int(x.mode)) else { return nil }
        let units = (0..<Int(x.n_units)).map { Int(x.units[$0]) }
        let wajh = x.wajh == 0 ? nil : tfa_reference_name(handle, x.wajh).map { String(cString: $0) }
        if x.wajh != 0, wajh == nil { return nil }
        return TajweedReferenceForm(start: x.ibtida != 0 ? .ibtida : .wasl, end: x.waqf != 0 ? .waqf : .wasl, mode: mode,
                                    crossAyah: x.cross_ayah != 0, wajh: wajh, units: units)
    }

    /// 43.5.2: the forms read in wasl across the ayah's two boundaries, as the reader splits them.
    func crossAyah(surah: Int, ayah: Int) -> TajweedReferenceCrossAyah? {
        guard all else { return nil }
        let s = Int32(surah), a = Int32(ayah)
        var sides: [[TajweedReferenceForm]] = []
        for side in Int32(0)...1 {
            var word: Int32 = 0
            let n = tfa_reference_cross_ayah(handle, s, a, side, &word, nil, 0)
            guard n >= 0 else { return nil }
            var idx = [Int32](repeating: 0, count: Int(n))
            if n > 0 { guard tfa_reference_cross_ayah(handle, s, a, side, &word, &idx, n) == n else { return nil } }
            var forms: [TajweedReferenceForm] = []
            for i in idx {
                guard let f = form(s, a, word, i) else { return nil }
                forms.append(f)
            }
            sides.append(forms)
        }
        return TajweedReferenceCrossAyah(previous: sides[0], next: sides[1])
    }

    /// 43.5.3: the wajh names, in id order.
    func names() -> [String] {
        let n = tfa_reference_name_count(handle)
        return n <= 0 ? [] : (1...n).compactMap { tfa_reference_name(handle, $0).map { String(cString: $0) } }
    }

    /// The engine's own canonical record of an ayah (`zf_tajweed_reference_ayah_json`), for the tests.
    func json(surah: Int, ayah: Int) -> String? {
        let n = tfa_reference_ayah_json(handle, Int32(surah), Int32(ayah), nil, 0)
        guard n >= 0 else { return nil }
        var buf = [CChar](repeating: 0, count: Int(n) + 1)
        guard tfa_reference_ayah_json(handle, Int32(surah), Int32(ayah), &buf, buf.count) == n else { return nil }
        return String(cString: buf)
    }

    static func counts(_ bits: UInt32) -> [Int] { (0...7).filter { bits & (1 << UInt32($0)) != 0 } }

    static func maddClass(_ c: Int) -> TajweedMaddClass? {
        switch c {
        case 1: return .fixed2
        case 2: return .muttasil
        case 3: return .free
        case 4: return .lazim
        case 5: return .consonantLength
        default: return nil
        }
    }

    static func mode(_ m: Int) -> TajweedFormMode? {
        switch m {
        case 0: return .plain
        case 1: return .sukun
        case 2: return .rawm
        case 3: return .ishmam
        default: return nil
        }
    }
}

/// SDK 4.1.0: one fetch of a pack at a time in the process; a caller that comes meanwhile for the same
/// pack waits for it and gets its outcome. Merged per pack (its SHA-256) in a store, and the fetches of different packs
/// in one store run one after the other (step 6 of one never meets the write of another). Merged per store, a fetch of
/// a second pack would get the first one's outcome and fetch nothing.
actor PackFetches {
    private static let shared = PackFetches()
    private var running: [String: Task<TajweedError?, Never>] = [:]
    /// Each store's last fetch, which the next fetch of another pack in it waits for.
    private var last: [String: Task<TajweedError?, Never>] = [:]

    private func task(store: String, pack: String,
                      _ make: @Sendable (Task<TajweedError?, Never>?) -> Task<TajweedError?, Never>) -> Task<TajweedError?, Never> {
        let key = store + "|" + pack
        if let t = running[key] { return t }
        let t = make(last[store])
        running[key] = t
        last[store] = t
        return t
    }

    private func ended(store: String, pack: String, _ t: Task<TajweedError?, Never>) {
        let key = store + "|" + pack
        if running[key] == t { running[key] = nil }
        if last[store] == t { last[store] = nil }
    }

    static func run(store: String, pack: String, _ body: @escaping @Sendable () async throws(TajweedError) -> Void) async throws(TajweedError) {
        let t = await shared.task(store: store, pack: pack) { (before: Task<TajweedError?, Never>?) -> Task<TajweedError?, Never> in
            Task { () -> TajweedError? in
                _ = await before?.value
                do throws(TajweedError) {
                    try await body()
                    return nil
                } catch {
                    return error
                }
            }
        }
        let e = await t.value
        await shared.ended(store: store, pack: pack, t)
        if let e { throw e }
    }
}
