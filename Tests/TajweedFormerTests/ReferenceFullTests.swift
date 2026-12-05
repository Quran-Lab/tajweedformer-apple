// Debug builds only: the Client tests stand in for the Core through StagingHooks.core, which a release build does not have.
#if DEBUG
import Compression
import CryptoKit
import Foundation
import XCTest
@testable import TajweedFormer

/// SDK 4.1.0, contract section 43 (`REFERENCE_FULL.md`, contract release 4.1.0, 1.23.6): the whole reference data from
/// the public signed pack, read by the open reader in the SDK's own code (tajweedformer-sdk's `reference.c`, API
/// version 5).
/// `reference43/` is a byte copy of the contract's `reference_vectors/` (41 ayahs, `index.json`, `table.zfx`); 43.8's
/// steps: each vector's words() and crossAyah() in the canonical JSON equal its bytes (the 12 `table.zfx` holds here, all
/// 41 on the live pack when it can be fetched), units() is the record's units with the bars, names() is `index.json`'s,
/// a pack that does not check is `pack_mismatch` and nothing is stored, `pack_download` before fetch(), `words(2, 287)`
/// `invalid_argument`, and removeModels() keeps the pack, whose second fetch() asks nothing.
final class ReferenceFullTests: XCTestCase {
    static var dir: URL { get throws { try XCTUnwrap(Bundle.module.url(forResource: "reference43", withExtension: nil, subdirectory: "Fixtures")) } }

    static func index() throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: try dir.appendingPathComponent("index.json"))) as? [String: Any])
    }

    static func vector(_ surah: Int, _ ayah: Int) throws -> Data { try Data(contentsOf: try dir.appendingPathComponent("\(surah)_\(ayah).json")) }

    /// The record of an ayah through the SDK's records, in the canonical JSON with one LF.
    static func record(_ r: PackReader, _ surah: Int, _ ayah: Int) throws -> Data {
        let words = try XCTUnwrap(r.words(surah: surah, ayah: ayah))
        let cross = try XCTUnwrap(r.crossAyah(surah: surah, ayah: ayah))
        return Data((ReferenceJSON.record(surah: surah, ayah: ayah, words: words, cross: cross) + "\n").utf8)
    }

    /// 43.8 step 2: the record's units with the word bar (1) between words.
    static func unitsWithBars(_ words: [TajweedReferenceWord]) -> [Int] {
        var out: [Int] = []
        for (i, w) in words.enumerated() {
            if i > 0 { out.append(1) }
            out += w.units
        }
        return out
    }

    func testTheVectorsOfTheTable() throws {
        let index = try Self.index()
        let table = try XCTUnwrap(index["table"] as? [String: Any])
        let file = try Self.dir.appendingPathComponent("table.zfx")
        let bytes = try Data(contentsOf: file)
        XCTAssertEqual(bytes.count, table["size"] as? Int)
        XCTAssertEqual(ReferencePacks.sha256(bytes), table["sha256"] as? String)
        let r = try PackReader(file: file, all: true)
        XCTAssertEqual(r.tokensSHA256, (index["pack"] as? [String: Any])?["tokens_sha256"] as? String)
        let ayahs = try XCTUnwrap(table["vector_ayahs"] as? [[Int]])
        XCTAssertEqual(ayahs.count, 12)
        for sa in ayahs {
            let (s, a) = (sa[0], sa[1])
            let want = try Self.vector(s, a)
            XCTAssertEqual(try Self.record(r, s, a), want, "\(s):\(a)")
            // the engine's own writer gives the same bytes
            XCTAssertEqual(r.json(surah: s, ayah: a).map { Data(($0 + "\n").utf8) }, want, "\(s):\(a) (zf_tajweed_reference_ayah_json)")
            let words = try XCTUnwrap(r.words(surah: s, ayah: a))
            let u = try XCTUnwrap(r.units(surah: s, ayah: a))
            XCTAssertEqual(u.units, Self.unitsWithBars(words), "\(s):\(a)")
            XCTAssertEqual(u.wordStarts, words.map(\.offset), "\(s):\(a)")
            // the units-only reader gives the same units
            XCTAssertEqual(try PackReader(file: file, all: false).units(surah: s, ayah: a)?.units, u.units)
        }
        // the table holds the names its ayahs use (12:11 and 77:20's), in the pack's id order; the pack's own seven are
        // checked on the pack itself (testTheVectorsOfTheLivePack)
        let all = try XCTUnwrap(index["names"] as? [String])
        XCTAssertEqual(r.names(), ["taamanna_ikhtilas", "nakhluqkum_naqis"])
        XCTAssertEqual(r.names(), all.filter { r.names().contains($0) })
        XCTAssertNil(r.words(surah: 3, ayah: 1), "an ayah the table does not have")
    }

    /// 43.8 steps 1 and 6 on the pack itself, when it can be fetched from Quran Lab's public CDN (no key): every vector,
    /// and the records of all 6,236 ayahs against `all_ayahs`.
    func testTheVectorsOfTheLivePack() async throws {
        let index = try Self.index()
        let pack = try XCTUnwrap(index["pack"] as? [String: Any])
        let path = try XCTUnwrap(pack["path"] as? String)
        var req = URLRequest(url: try XCTUnwrap(URL(string: "https://cdn.quranlab.ai" + path)))
        req.timeoutInterval = 30
        let gz: Data
        do {
            let (d, resp) = try await URLSession.shared.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw XCTSkip("the pack is not served here: \(resp)") }
            gz = d
        } catch let e as XCTSkip {
            throw e
        } catch {
            throw XCTSkip("no network to the CDN: \(error)")
        }
        XCTAssertEqual(ReferencePacks.sha256(gz), pack["gz_sha256"] as? String)
        let tmp = Fixtures.storage()
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let gzFile = tmp.appendingPathComponent("p.gz"), plain = tmp.appendingPathComponent("p.zfx")
        try gz.write(to: gzFile)
        let out = try Gzip.inflate(gzFile, to: plain)
        XCTAssertEqual(out.sha256, pack["sha256"] as? String)
        let r = try PackReader(file: plain, all: true)
        let vectors = try XCTUnwrap(index["vectors"] as? [[String: Any]])
        XCTAssertEqual(vectors.count, 41)
        for v in vectors {
            let s = try XCTUnwrap(v["surah"] as? Int), a = try XCTUnwrap(v["ayah"] as? Int)
            XCTAssertEqual(try Self.record(r, s, a), try Self.vector(s, a), "\(s):\(a)")
        }
        XCTAssertEqual(r.names(), index["names"] as? [String])
        let all = try XCTUnwrap(index["all_ayahs"] as? [String: Any])
        var h = SHA256()
        var n = 0
        for s in 1...114 {
            for a in 1...QuranIndex.ayahs[s - 1] {
                let rec = try Self.record(r, s, a)
                h.update(data: rec)
                n += rec.count
            }
        }
        XCTAssertEqual(n, all["bytes"] as? Int)
        XCTAssertEqual(h.finalize().map { String(format: "%02x", $0) }.joined(), all["sha256"] as? String)
    }

    /// 43.3: the config's object is used only when every field is present and well formed.
    func testTheConfigsPackIsReadOnlyWhenWellFormed() throws {
        let index = try Self.index()
        let pack = try XCTUnwrap(index["pack"] as? [String: Any])
        var good: [String: Any] = [:]
        for k in ["riwaya", "path", "sha256", "size", "gz_sha256", "gz_size", "tokens_sha256"] { good[k] = pack[k] }
        let p = try XCTUnwrap(ReferencePack(JSONValue(any: good)))
        XCTAssertEqual(p.size, 5_489_848)
        XCTAssertEqual(p.gzSize, 1_001_765)
        var extra = good
        extra["later"] = "ignored"
        XCTAssertNotNil(ReferencePack(JSONValue(any: extra)), "a field added later is ignored")
        let bad: [(String, Any?)] = [("riwaya", "warsh"), ("sha256", String(repeating: "A", count: 64)), ("gz_sha256", "ab"),
                                     ("tokens_sha256", nil), ("size", 0), ("size", (64 << 20) + 1), ("gz_size", 1.5), ("gz_size", "1001765"),
                                     ("path", "/reference/hafs/x/expected_tj3.zfx.gz"), ("path", (good["path"] as! String) + "?")]
        for (k, v) in bad {
            var o = good
            o[k] = v
            XCTAssertNil(ReferencePack(JSONValue(any: o)), "\(k) \(String(describing: v))")
        }
        XCTAssertNil(ReferencePack(nil))
        XCTAssertNil(ReferencePack(JSONValue(any: "x")))
    }

    // MARK: through a Client (43.4)

    /// gzip of `data` (one member, no name, mtime 0).
    static func gzip(_ data: Data) -> Data {
        let cap = data.count + 1024
        var out = Data(count: cap)
        let n = out.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) -> Int in
            data.withUnsafeBytes { (src: UnsafeRawBufferPointer) -> Int in
                compression_encode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, cap, src.bindMemory(to: UInt8.self).baseAddress!,
                                          data.count, nil, COMPRESSION_ZLIB)
            }
        }
        var gz = Data([0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 3])
        gz += out.prefix(n)
        var crc = CRC32()
        crc.update(data)
        for v in [crc.value, UInt32(truncatingIfNeeded: data.count)] { gz += Data([UInt8(v & 0xff), UInt8((v >> 8) & 0xff), UInt8((v >> 16) & 0xff), UInt8(v >> 24)]) }
        return gz
    }

    /// The table of the vectors served as a pack named by the config (`wrong`: the config names other gzip bytes).
    static func packConfig(_ table: Data, wrong: Bool = false) -> (config: [String: Any], path: String, gz: Data) {
        let sha = ReferencePacks.sha256(table), gz = gzip(table)
        let path = "/reference/hafs/\(sha)/expected_tj3.zfx.gz"
        let ref: [String: Any] = ["riwaya": "hafs", "path": path, "sha256": sha, "size": table.count,
                                  "gz_sha256": wrong ? String(repeating: "0", count: 64) : ReferencePacks.sha256(gz), "gz_size": gz.count,
                                  "tokens_sha256": TwoContextBuild.tokensSHA256]
        return (["reference": ref], path, gz)
    }

    static let packGets = Locked(0)

    /// The Client of NoWaitTests (a build of the V4 tokens), its config naming the pack.
    func client(_ storage: URL, wrong: Bool = false, ownTable: Bool = false) async throws -> (TajweedClient, TajweedModel) {
        NoWaitHarness.setUp(connection: .unmetered)
        let table = try Data(contentsOf: try Self.dir.appendingPathComponent("table.zfx"))
        let (extra, path, gz) = Self.packConfig(table, wrong: wrong)
        let built = try TwoContextBuild.manifest(reference: ownTable)
        let config = CloudFixtures.config(models: ["Quran-Lab/tajweedformer-v4": built.build], extra: extra)
        let routes = CloudFixtures.server(config: config, extra: { (s: StubProtocol.Seen) -> StubProtocol.Reply? in
            if s.url.path == path {
                Self.packGets.withLock { $0 += 1 }
                return StubProtocol.Reply(status: 200, headers: ["content-type": "application/gzip"], body: gz)
            }
            guard let p = TwoContextBuild.path(s) else { return nil }
            if p == ModelManifest.fileName { return StubProtocol.Reply(status: 200, headers: ["content-type": "application/json"], body: built.data) }
            guard let d = TwoContextBuild.data(p) else { return StubProtocol.Reply(status: 404) }
            return ModelDownloadTests.served(s, data: d)
        })
        StubProtocol.reset(routes)
        let client = try NoWaitHarness.client(storage)
        let model = try await client.model()
        return (client, model)
    }

    override func tearDown() {
        NoWaitHarness.tearDown()
        Self.packGets.withLock { $0 = 0 }
    }

    func testAPackIsFetchedOnceAndReadOfflineAndKeptWhenModelsGo() async throws {
        let storage = CloudFixtures.storage()
        let (client, model) = try await client(storage)
        defer { client.close() }
        let ref = try XCTUnwrap(model.reference, "the config names a pack of the model's tokens: there is a reference (43.4.1)")
        XCTAssertFalse(ref.isDownloaded)
        // 43.7: before fetch() the pack's calls are pack_download; a surah or ayah the Quran does not have is checked first
        XCTAssertThrowsError(try ref.words(surah: 1, ayah: 1)) { e in
            let t = e as? TajweedError
            XCTAssertEqual(t?.code, "reference_missing")
            XCTAssertEqual([t?.cause?.stage, t?.cause?.reason, t?.cause?.errorCode], ["verify", "missing", "pack_download"])
        }
        XCTAssertThrowsError(try ref.words(surah: 2, ayah: 287)) { e in XCTAssertEqual((e as? TajweedError)?.code, "invalid_argument") }
        try await ref.fetch()
        XCTAssertTrue(ref.isDownloaded)
        XCTAssertEqual(Self.packGets.withLock { $0 }, 1)
        let sha = ReferencePacks.sha256(try Data(contentsOf: try Self.dir.appendingPathComponent("table.zfx")))
        XCTAssertTrue(FileManager.default.fileExists(atPath: storage.appendingPathComponent("reference/hafs/\(sha)/expected_tj3.zfx").path))
        // 43.8 steps 1 to 3, through the public API
        let words = try ref.words(surah: 1, ayah: 1)
        let cross = try ref.crossAyah(surah: 1, ayah: 1)
        XCTAssertEqual(Data((ReferenceJSON.record(surah: 1, ayah: 1, words: words, cross: cross) + "\n").utf8), try Self.vector(1, 1))
        XCTAssertEqual(try ref.units(surah: 1, ayah: 1).units, Self.unitsWithBars(words), "a build with no table of its own: units() reads the pack")
        XCTAssertEqual(try ref.names(), ["taamanna_ikhtilas", "nakhluqkum_naqis"], "the names the table holds")
        // 43.8 step 5: removeModels() leaves the pack, and a second fetch() asks nothing
        try client.removeModels()
        XCTAssertTrue(FileManager.default.fileExists(atPath: storage.appendingPathComponent("reference/hafs/\(sha)/expected_tj3.zfx").path))
        try await ref.fetch()
        XCTAssertEqual(Self.packGets.withLock { $0 }, 1, "no request")
    }

    /// 43.4.3: a build that ships its own table whose file was never fetched reads
    /// the pack in units(), when the pack names the model's tokens; before any fetch it is not_fetched, as before.
    func testUnitsReadThePackWhenTheBuildsOwnTableIsNotOnTheDevice() async throws {
        let storage = CloudFixtures.storage()
        let (client, model) = try await client(storage, ownTable: true)
        defer { client.close() }
        let ref = try XCTUnwrap(model.reference)
        XCTAssertThrowsError(try ref.units(surah: 1, ayah: 1)) { e in
            XCTAssertEqual((e as? TajweedError)?.cause?.errorCode, "not_fetched", "units() keeps its errors")
        }
        try await ref.fetch()
        XCTAssertFalse(FileManager.default.fileExists(atPath: model.folder.directory.appendingPathComponent(String(TwoContextBuild.referenceFile.path.dropLast(4)) + ".qld").path),
                       "the build's own table was not fetched: the pack was")
        XCTAssertEqual(try ref.units(surah: 1, ayah: 1).units, Self.unitsWithBars(try ref.words(surah: 1, ayah: 1)))
    }

    /// The Client of NoWaitTests over a stub server whose pack answers are `body`'s (counted in `packGets`), and whose
    /// build's own reference file requests are counted in `ownGets`; the config names the vectors' pack when `named`.
    func client(_ storage: URL, named: Bool, ownTable: Bool, body: Locked<Data>? = nil,
                ownGets: Locked<Int>) async throws -> (TajweedClient, TajweedModel, Data) {
        NoWaitHarness.setUp(connection: .unmetered)
        let table = try Data(contentsOf: try Self.dir.appendingPathComponent("table.zfx"))
        let (extra, path, gz) = Self.packConfig(table)
        let built = try TwoContextBuild.manifest(reference: ownTable)
        let config = CloudFixtures.config(models: ["Quran-Lab/tajweedformer-v4": built.build], extra: named ? extra : [:])
        let routes = CloudFixtures.server(config: config, extra: { (s: StubProtocol.Seen) -> StubProtocol.Reply? in
            if s.url.path == path {
                Self.packGets.withLock { $0 += 1 }
                return StubProtocol.Reply(status: 200, headers: [:], body: body?.withLock { $0 } ?? gz)
            }
            guard let p = TwoContextBuild.path(s) else { return nil }
            if p == ModelManifest.fileName { return StubProtocol.Reply(status: 200, headers: ["content-type": "application/json"], body: built.data) }
            if p == TwoContextBuild.referenceFile.path { ownGets.withLock { $0 += 1 } }
            guard let d = TwoContextBuild.data(p) else { return StubProtocol.Reply(status: 404) }
            return ModelDownloadTests.served(s, data: d)
        })
        StubProtocol.reset(routes)
        let client = try NoWaitHarness.client(storage)
        return (client, try await client.model(), gz)
    }

    /// 43.7: a 2xx answer whose length is not `gz_size` (a host that served another object, a captive
    /// portal) is `pack_download` (`download`, `http`, its status), nothing kept, no security signal; only bytes of the
    /// right length that fail their hash are `pack_mismatch` (`download`, `hash`). Before this fix both were
    /// pack_mismatch.
    func testAnAnswerOfAnotherLengthIsAFailedDownloadNotAMismatch() async throws {
        let storage = CloudFixtures.storage()
        let body = Locked(Data("<html>sign in to this Wi-Fi first</html>".utf8))
        let (client, model, gz) = try await client(storage, named: true, ownTable: false, body: body, ownGets: Locked(0))
        defer { client.close() }
        let ref = try XCTUnwrap(model.reference)
        do {
            try await ref.fetch()
            XCTFail("a page that is not the pack")
        } catch {
            XCTAssertEqual([error.cause?.stage, error.cause?.reason, error.cause?.errorCode], ["download", "http", "pack_download"])
            XCTAssertEqual(error.cause?.httpStatus, 200)
        }
        XCTAssertFalse(ref.isDownloaded, "nothing kept")
        let packs = storage.appendingPathComponent("reference/hafs")
        let left = ((try? FileManager.default.contentsOfDirectory(atPath: packs.path)) ?? []).flatMap { (d: String) -> [String] in
            (try? FileManager.default.contentsOfDirectory(atPath: packs.appendingPathComponent(d).path)) ?? []
        }
        XCTAssertEqual(left, [], "nothing stored")
        // the right length, one byte changed: the hash
        var bad = gz
        bad[bad.startIndex + 20] ^= 0xff
        body.withLock { $0 = bad }
        do {
            try await ref.fetch()
            XCTFail("bytes that do not check")
        } catch {
            XCTAssertEqual([error.cause?.stage, error.cause?.reason, error.cause?.errorCode], ["download", "hash", "pack_mismatch"])
        }
        body.withLock { $0 = gz }
        try await ref.fetch()
        XCTAssertTrue(ref.isDownloaded)
    }

    /// 43.4.2: fetch() makes no request whenever the pack in force is stored, also when the config
    /// names no pack and the build ships its own reference file: neither the pack nor the build's own file is asked, and
    /// isDownloaded agrees (true before and after).
    func testAStoredPackInForceIsNeverAskedAgainWithNoPackNamed() async throws {
        let storage = CloudFixtures.storage()
        let own = Locked(0)
        let (client, model, _) = try await client(storage, named: false, ownTable: true, ownGets: own)
        defer { client.close() }
        // the pack of the model's tokens stored (fetched under an earlier config)
        let table = try Data(contentsOf: try Self.dir.appendingPathComponent("table.zfx"))
        let file = ReferencePacks(storage: storage).file("hafs", ReferencePacks.sha256(table))
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try table.write(to: file)
        let ref = try XCTUnwrap(model.reference)
        XCTAssertTrue(ref.isDownloaded, "the stored pack of the model's tokens is the pack in force")
        try await ref.fetch()
        XCTAssertEqual(own.withLock { $0 }, 0, "the build's own file not asked")
        XCTAssertEqual(Self.packGets.withLock { $0 }, 0, "the pack not asked")
        XCTAssertTrue(ref.isDownloaded)
        XCTAssertEqual(try ref.words(surah: 1, ayah: 1).count, 4)
    }

    /// 43.8 step 4: a pack whose bytes do not check is pack_mismatch (download, hash), and nothing is stored.
    func testAPackThatDoesNotCheckIsNotStored() async throws {
        let storage = CloudFixtures.storage()
        let (client, model) = try await client(storage, wrong: true)
        defer { client.close() }
        let ref = try XCTUnwrap(model.reference)
        do {
            try await ref.fetch()
            XCTFail("the bytes are not the ones the config names")
        } catch {
            XCTAssertEqual(error.code, "reference_missing")
            XCTAssertEqual([error.cause?.stage, error.cause?.reason, error.cause?.errorCode], ["download", "hash", "pack_mismatch"])
        }
        let packs = storage.appendingPathComponent("reference/hafs")
        let left = ((try? FileManager.default.contentsOfDirectory(atPath: packs.path)) ?? []).flatMap { (d: String) -> [String] in
            (try? FileManager.default.contentsOfDirectory(atPath: packs.appendingPathComponent(d).path)) ?? []
        }
        XCTAssertEqual(left, [], "nothing stored")
        XCTAssertFalse(ref.isDownloaded)
    }
}
#endif
