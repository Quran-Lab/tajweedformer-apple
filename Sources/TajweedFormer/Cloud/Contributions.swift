import CryptoKit
import Foundation
import Security

/// One shared recording in the outbox. Since 2.0.3 a recording holds the takes that followed one another within the
/// join window (`TakeJoin`): one Ogg stream, one upload id.
struct Contribution: Sendable, Hashable, Identifiable {
    enum Status: Sendable, Hashable {
        /// Recording, waiting to upload, or uploading.
        case queued
        /// Every segment of the ended session is in Quran Lab's storage.
        case uploaded
        /// The server refused it for good, with its error code. The local copy is gone.
        case failed(code: String, message: String)
    }

    /// The session's upload id (32 hex), also the server's id for it.
    let id: String
    /// Audio segments closed so far.
    let segments: Int
    /// Bytes of audio closed so far.
    let bytes: Int64
    /// Known once the session has ended (0 before).
    let durationMs: Int
    /// The session's UTC day.
    let day: String
    /// Nil while the session runs; false when it failed, was cancelled, or the app was killed.
    let completed: Bool?
    let status: Status
    let attempts: Int
    /// Why the last attempt did not finish; nil once it has.
    let lastError: String?
    /// The bitrate (bit/s) of each closed segment, in segment order (2.0.1: the adaptive bitrate, 192000 to 32000).
    let segmentBitrates: [Int]
    /// The takes in the recording so far (2.0.3): 1, or more when takes in a row joined it.
    let takes: Int
}

/// The random contributor id of this install: 128 bits, 32 lowercase hex, in the Keychain (this
/// device only, never synced), sent only with shared sessions. The server keeps only an HMAC of
/// it with the app id. Where the Keychain is unavailable (a test binary without entitlements) it
/// is a file in the SDK's storage.
///
/// 3.1.4: an id that is there and cannot be read is not "no id". No new one is made then, the stored one is not
/// replaced, and nothing is shared or deleted under another name until it reads (`stored`, `id`). Until 3.1.3 an
/// id that could not be read was replaced by a new one.
enum Contributor {
    static let service = "quranlab.sdk"
    static let account = "contributor"

    /// The id as the device has it, in three results: read, never made. An item that is not an id (32 lowercase
    /// hex) is there and cannot be read.
    static func stored(storage: URL) -> StoredRead<String> {
        switch ContributorKeychain.item(account, file: file(storage)) {
        case .missing: return .missing
        case .unreadable(let why): return .unreadable(why)
        case .value(let d):
            guard let s = String(data: d, encoding: .utf8), valid(s) else { return .unreadable(.damaged("not a contributor id")) }
            return .value(s)
        }
    }

    /// The id, made now when the device has none. Nil while the one it has cannot be read: none is made then.
    static func id(storage: URL) -> String? {
        switch stored(storage: storage) {
        case .value(let v): return v
        case .unreadable: return nil
        case .missing:
            var bytes = [UInt8](repeating: 0, count: 16)
            _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
            let v = Data(bytes).hex
            ContributorKeychain.keep(account, Data(v.utf8), file: file(storage))
            if case .value(let kept) = stored(storage: storage) { return kept }
            return v
        }
    }

    /// Whether the contributor's id, device key and recovery code are in hand: the device gives each of them, or
    /// has none yet (the first share makes it). False while one of them is there and the device does not give it:
    /// nothing is sent then. (The key's stored bytes are asked for here, not a key ready to sign: an upload needs
    /// no signature.)
    static func isReadable(storage: URL) -> Bool {
        !stored(storage: storage).isUnreadable
            && !ContributorKey.stored(ContributorKey.keyAccount, storage: storage).isUnreadable
            && !ContributorKey.stored(ContributorKey.codeAccount, storage: storage).isUnreadable
    }

    /// A new contributor: the code, the device key and the recovery code all go (the next share makes new ones).
    static func reset(storage: URL) {
        ContributorKeychain.delete(account)
        try? FileManager.default.removeItem(at: file(storage))
        ContributorKey.reset(storage: storage)
    }

    static func query() -> [String: Any] { ContributorKeychain.query(account) }

    private static func file(_ storage: URL) -> URL { storage.appendingPathComponent("cloud/contributor") }

    private static func valid(_ s: String) -> Bool { s.count == 32 && s.allSatisfy { $0.isHexDigit && !$0.isUppercase } }
}

/// The API's sharing routes and the PUTs to storage.
///
/// `POST /v1/uploads` (the session JSON, `x-qlab-id`) answers with presigned PUT URLs for segments
/// 1 to 20, each for its own key `v1/{id}/seg-NNNNN.opus` (`.oga` for a FLAC session, 4.0), signed by the server (content-type
/// `audio/ogg` signed, valid 7 days); `POST /v1/uploads/{id}/urls?from=n` answers the next batch, or
/// fresh URLs for the same numbers. The segments go straight to storage as plain PUTs to those URLs. That
/// is all: nothing is sent at the end.
struct ContributionClient: Sendable {
    let http: HTTPClient
    let apiURL: URL

    /// A presigned PUT URL for segment `n`.
    struct SegmentURL: Codable, Sendable, Hashable {
        var n: Int
        var url: URL
        var expiresAt: Date

        /// Usable for a PUT that starts now (five minutes of margin for a slow start).
        func fresh(at now: Date) -> Bool { expiresAt.timeIntervalSince(now) > 300 }
    }

    func startRequest(id: String, session: Data, token: String) -> URLRequest {
        var r = URLRequest(url: apiURL.appendingPathComponent("v1/uploads"))
        r.httpMethod = "POST"
        r.setValue("Bearer \(token)", forHTTPHeaderField: "authorization")
        r.setValue("application/json", forHTTPHeaderField: "content-type")
        r.setValue(id, forHTTPHeaderField: "x-qlab-id")
        r.httpBody = session
        return r
    }

    /// URLs for segments `from` to `from + 19`.
    func urlsRequest(id: String, from: Int, contributor: String, token: String) -> URLRequest {
        var c = URLComponents(url: apiURL.appendingPathComponent("v1/uploads/\(id)/urls"), resolvingAgainstBaseURL: false)!
        c.queryItems = [URLQueryItem(name: "from", value: String(from))]
        var r = URLRequest(url: c.url!)
        r.httpMethod = "POST"
        r.setValue("Bearer \(token)", forHTTPHeaderField: "authorization")
        r.setValue(contributor, forHTTPHeaderField: "x-qlab-contributor")
        return r
    }

    /// `POST /v1/uploads/{id}/takes` (2.0.3): the take boundaries of a recording of two or more takes, after its last
    /// segment. Idempotent: the server replaces the list.
    func takesRequest(id: String, takes: [ShareTake], contributor: String, token: String) -> URLRequest {
        var r = URLRequest(url: apiURL.appendingPathComponent("v1/uploads/\(id)/takes"))
        r.httpMethod = "POST"
        r.setValue("Bearer \(token)", forHTTPHeaderField: "authorization")
        r.setValue("application/json", forHTTPHeaderField: "content-type")
        r.setValue(contributor, forHTTPHeaderField: "x-qlab-contributor")
        r.httpBody = ShareFiles.takesBody(takes)
        return r
    }

    /// The URLs in an answer of either route; nil when it has none.
    static func urls(_ resp: HTTPClient.Response, id: String) -> [SegmentURL]? {
        guard let o = (try? JSONSerialization.jsonObject(with: resp.body)) as? [String: Any], o["id"] as? String == id,
              let list = o["urls"] as? [[String: Any]] else { return nil }
        let out = list.compactMap { u -> SegmentURL? in
            guard let n = u["n"] as? Int, n > 0, let url = (u["url"] as? String).flatMap(URL.init(string:)),
                  let exp = u["expires_at"] as? Double else { return nil }
            return SegmentURL(n: n, url: url, expiresAt: Date(timeIntervalSince1970: exp))
        }
        return out.isEmpty ? nil : out
    }

    /// A plain PUT of one segment to its presigned URL. content-type is signed into the URL, so it
    /// must be exactly `audio/ogg`; content-length is set so the body is never sent chunked.
    static func putRequest(_ u: SegmentURL, contentType: String, bytes: Int64) -> URLRequest {
        var r = URLRequest(url: u.url)
        r.httpMethod = "PUT"
        r.setValue(contentType, forHTTPHeaderField: "content-type")
        r.setValue(String(bytes), forHTTPHeaderField: "content-length")
        return r
    }

    /// The session JSON sent at the start. `audio.sample_rate` is the coded rate (48 kHz for Opus);
    /// `input_sample_rate` the capture rate (Opus resamples anything else to 48 kHz first), and
    /// `input_route` the kind of input (`AudioRoute`, no device names). A session has one input
    /// rate: the recognizer ends a session whose input rate changes, so no mixed-rate field.
    /// `consentTextSHA256`: the hash of the app's own consent wording the learner agreed to (2.0.1); sent only then,
    /// next to `consent_version` (a server before 2.0.1 refuses unknown fields).
    /// SDK 4.0 (SHARING_40.md 19.5): `flac`, a recording in the lossless form: its `audio` is
    /// `{"codec":"flac","container":"ogg","sample_rate":<the capture rate>,"channels":1,"bits_per_sample":16,
    /// "input_sample_rate":<the same>,"input_route"}`; and `device_model` (19.2, `DeviceModel`), when there is one.
    static func session(modelRevision: String?, backend: String, weightsSHA256: String?, consentVersion: String?,
                        contributor: String, day: String, inputSampleRate: Int, inputRoute: String,
                        contributorKey: String? = nil, recoveryHash: String? = nil, consentTextSHA256: String? = nil,
                        modelBuild: String? = nil, takeSeq: Int? = nil, gapMsPrev: Int? = nil, flac: Bool = false,
                        deviceModel: String? = DeviceModel.current) -> Data {
        // SDK 3.0.0: `model_revision` is the model version, with the build id (40 hex) next to it
        var decode: [String: Any] = ["model_revision": modelRevision.map { String($0.prefix(64)) as Any } ?? NSNull(), "backend": backend,
                                     "weights_sha256": weightsSHA256.map { $0 as Any } ?? NSNull(), "sdk_version": SDKInfo.version]
        if let modelBuild, modelBuild.range(of: "^[0-9a-f]{40}$", options: .regularExpression) != nil { decode["model_build"] = modelBuild }
        let audio: [String: Any] = flac
            ? ["codec": "flac", "container": "ogg", "sample_rate": inputSampleRate, "channels": 1, "bits_per_sample": 16,
               "input_sample_rate": inputSampleRate, "input_route": inputRoute]
            : ["codec": "opus", "container": "ogg", "sample_rate": Int(OggOpusWriter.rate), "channels": 1,
               "input_sample_rate": inputSampleRate, "input_route": inputRoute]
        var o: [String: Any] = [
            "format": 1,
            "audio": audio,
            "decode": decode,
            "contributor": contributor,
            "day": day,
            "device_class": DeviceContext.deviceClass,
            "os_major": DeviceContext.osMajor,
        ]
        if let deviceModel { o["device_model"] = deviceModel }
        if let consentVersion { o["consent_version"] = consentVersion }
        if let consentTextSHA256, consentVersion?.hasPrefix("custom-") == true { o["consent_text_sha256"] = consentTextSHA256 }
        // the learner's deletion credential: the device key's public half and the hash of the
        // recovery code; the server binds them to the contributor once
        if let contributorKey { o["contributor_key"] = contributorKey }
        if let recoveryHash { o["recovery_hash"] = recoveryHash }
        // SDK 3.0.0: this install's count of shared recordings, and the wall gap from its previous recording's last
        // take (a multiple of 100, at most an hour; absent for the first and after more than an hour). No identifier.
        if let takeSeq, takeSeq >= 1 {
            o["take_seq"] = takeSeq
            if let gapMsPrev, (0...Int(ShareSequencer.gapMaxMs)).contains(gapMsPrev) { o["gap_ms_prev"] = gapMsPrev }
        }
        return (try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
    }
}

/// The files of one shared session in its outbox folder. The capture writes the session JSON,
/// the segments and a marker per closed segment, and `end.json`; the outbox writes only
/// `item.json`. Since 2.0.3 a recording that holds two or more takes also has `takes.json`
/// (`{"takes":[{"start_ms","gap_ms"}]}`, rewritten when a take joins), which the outbox sends after the last segment.
enum ShareFiles {
    /// Tests only (SDK 4.0.2, section 29, `share_write_40.json`): every write of a recording fails, as on a full disk
    /// (a page of a segment, a marker, `capture.json`, the take list, `end.json`, the recovery's own writes).
    static let refusesWrites = Locked(false)

    /// Throws as a write on a full disk does while `refusesWrites` is on.
    static func checkWritable() throws {
        if refusesWrites.withLock({ $0 }) { throw CocoaError(.fileWriteOutOfSpace) }
    }

    static let session = "session.json"
    static let capture = "capture.json"
    static let end = "end.json"
    static let takesFile = "takes.json"
    /// The count of the learner's changes of mind the recording was begun under (3.0.1, rule R5). On the device
    /// only: it is no part of what is uploaded.
    static let stampFile = "stamp.json"
    static func name(_ n: Int) -> String { String(format: "seg-%05d", n) }

    /// The audio file of segment `n`: `seg-NNNNN.opus`, or `seg-NNNNN.oga` in an Ogg FLAC recording (SDK 4.0).
    static func audioName(_ n: Int, flac: Bool) -> String { name(n) + (flac ? ".oga" : ".opus") }

    /// A closed segment: its size and hash, where the stream stood, and the bitrate it was encoded at (absent in
    /// markers of SDKs before 2.0.1, which encoded at 192000; 0 for FLAC).
    struct Marker: Codable, Sendable {
        var n: Int
        var bytes: Int64
        var sha256: String
        var granule: Int64
        var bitrate: Int?
        /// SDK 4.0: the rate of an Ogg FLAC segment, whose granule counts samples at that rate (absent: Opus, whose
        /// granule counts 48 kHz samples).
        var rate: Int?

        /// The segment's audio file in its folder.
        var audioFile: String { ShareFiles.audioName(n, flac: rate != nil) }
    }

    struct End: Codable, Sendable {
        var durationMs: Int
        var completed: Bool
    }

    /// Written when the capture starts and again as each segment opens, so recovery of a killed capture knows the
    /// bitrate of the segment it closes.
    struct Capture: Codable, Sendable {
        var preSkip: Int
        /// The bitrate of each segment opened so far, in order.
        var bitrates: [Int]?
        /// SDK 4.0: the capture rate of an Ogg FLAC recording (its segments are `.oga`); absent for Opus.
        var rate: Int?
    }

    /// `stamp.json`.
    struct Stamp: Codable, Sendable {
        var count: Int
    }

    /// The count a recording's folder is stamped with, in three results. A recording of an SDK before 3.0.1 has
    /// no stamp (`missing`): it reads as begun under count 0. A stamp that is there and cannot be read is not that
    /// (3.1.4): its recording is neither one of an earlier consent nor one that may be sent, until the stamp reads.
    /// Until 3.1.3 a stamp that could not be read was count 0, and the recording was deleted unsent.
    static func stamp(_ folder: URL) -> StoredRead<Int> {
        stored(Stamp.self, folder.appendingPathComponent(stampFile)).map { (s: Stamp) -> Int in s.count }
    }

    /// Whether a recording whose stamp read as `stamp` was begun under the count `count`; nil while the stamp
    /// cannot be read.
    static func stamped(_ stamp: StoredRead<Int>, with count: Int) -> Bool? {
        switch stamp {
        case .missing: return count == 0
        case .value(let c): return c == count
        case .unreadable: return nil
        }
    }

    /// `takes.json`, and the body of the take list call.
    struct TakeList: Codable, Sendable {
        var takes: [ShareTake]
    }

    /// The take list as `POST /v1/uploads/{id}/takes` gets it and as `takes.json` keeps it, the same bytes in every
    /// SDK: `{"takes":[{"start_ms":0,"gap_ms":0},...]}`.
    static func takesBody(_ takes: [ShareTake]) -> Data {
        let entries = takes.map { (t: ShareTake) -> String in "{\"start_ms\":\(t.start_ms),\"gap_ms\":\(t.gap_ms)}" }
        return Data(("{\"takes\":[" + entries.joined(separator: ",") + "]}").utf8)
    }

    /// `takes.json`: the recording's takes so far (written when a take joins, so two or more), replaced in one step.
    static func writeTakes(_ folder: URL, _ takes: [ShareTake]) throws {
        try checkWritable()
        try takesBody(takes).write(to: folder.appendingPathComponent(takesFile), options: StorageProtection.atomic)
    }

    /// The takes of a recording in three results. `.value(nil)`: it has one take (no file), or the file was read
    /// and is not a take list: the first entry with gap 0, starting after its pre-roll (0 without one, at most the
    /// ring's second; SDK 3.0.0), `start_ms` strictly increasing, each gap 0 to 60000, at most `TakeJoin.maxTakes`
    /// entries. A file the system does not give is `unreadable` (3.1.4): the list is neither sent nor dropped then.
    static func storedTakes(_ folder: URL) -> StoredRead<[ShareTake]?> {
        switch StorageSeam.read(folder.appendingPathComponent(takesFile)) {
        case .missing: return .value(nil)
        case .unreadable(let why): return .unreadable(why)
        case .value(let d):
            // bytes that were read and are not a take list: no list, as before 3.1.4 (the recording is uploaded
            // all the same, without its take boundaries)
            guard let list = (try? JSONDecoder().decode(TakeList.self, from: d))?.takes,
                  (2...TakeJoin.maxTakes).contains(list.count), list[0].gap_ms == 0,
                  (0...ShareFeed.ringMs).contains(list[0].start_ms) else { return .value(nil) }
            for (i, t) in list.enumerated() {
                guard t.gap_ms >= 0, t.gap_ms <= TakeJoin.maxWindowMs else { return .value(nil) }
                if i > 0, t.start_ms <= list[i - 1].start_ms { return .value(nil) }
            }
            return .value(list)
        }
    }

    /// The takes of a recording, or nil when it has one take or the file is not a take list.
    static func takes(_ folder: URL) -> [ShareTake]? {
        // unreadable is taken as not there here, because this is the count of takes a recording's status shows
        if case .value(let list) = storedTakes(folder) { return list }
        return nil
    }

    /// Keeps the takes that start inside the first `durationMs` of the recording (what a recovery left of it); fewer
    /// than two left: no list (the file goes). A list that cannot be read is left as it is.
    static func trimTakes(_ folder: URL, durationMs: Int) {
        let url = folder.appendingPathComponent(takesFile)
        guard FileManager.default.fileExists(atPath: url.path), case .value(let read) = storedTakes(folder) else { return }
        let all = read ?? []
        let kept = all.filter { $0.start_ms < durationMs }
        if kept.count < 2 {
            try? FileManager.default.removeItem(at: url)
        } else if kept.count < all.count {
            try? writeTakes(folder, kept)
        }
    }

    static func sha256(_ url: URL) -> (Int64, String)? {
        guard !StorageSeam.refuses(url), let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        var hash = SHA256Hasher()
        var n: Int64 = 0
        while let d = try? h.read(upToCount: 1 << 20), !d.isEmpty {
            hash.update(d)
            n += Int64(d.count)
        }
        return (n, hash.hex)
    }

    static func write<T: Encodable>(_ v: T, _ url: URL) throws {
        try checkWritable()
        try JSONEncoder().encode(v).write(to: url, options: StorageProtection.atomic)
    }

    /// One of a recording's JSON files in three results (3.1.4).
    static func stored<T: Decodable>(_ t: T.Type, _ url: URL) -> StoredRead<T> {
        StorageSeam.read(url).decoded(t)
    }

    static func read<T: Decodable>(_ t: T.Type, _ url: URL) -> T? {
        // unreadable is taken as not there here, because this read serves what a recording's status shows (its
        // length, whether it ended); whatever decides an upload or a deletion reads with `stored`
        stored(t, url).takingUnreadableAsMissing
    }

    /// Closes segment `n`: its marker, from the files as they are on disk. `rate`: a FLAC segment's (4.0).
    static func mark(_ folder: URL, n: Int, granule: Int64, bitrate: Int?, rate: Int? = nil) throws {
        let base = folder.appendingPathComponent(name(n))
        guard let (bytes, sha) = sha256(folder.appendingPathComponent(audioName(n, flac: rate != nil))) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        try write(Marker(n: n, bytes: bytes, sha256: sha, granule: granule, bitrate: bitrate, rate: rate),
                  base.appendingPathExtension("json"))
    }

    /// Seconds of audio in closed segments not uploaded yet, over every session under `root` (an uploaded segment's
    /// audio file is gone, its marker stays): segment n lasts (granule n - granule n-1) / 48000, segment 1 from 0; a
    /// FLAC segment's (4.0) over its own rate.
    static func backlogSeconds(root: URL) -> Double {
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: root.path)) ?? []
        var samples: Int64 = 0
        var flacSeconds = 0.0
        for id in names where id.count == 32 {
            let folder = root.appendingPathComponent(id, isDirectory: true)
            var previous: Int64 = 0
            for m in markers(folder) {
                let audio = folder.appendingPathComponent(m.audioFile)
                if fm.fileExists(atPath: audio.path) {
                    if let rate = m.rate, rate > 0 {
                        flacSeconds += Double(max(0, m.granule - previous)) / Double(rate)
                    } else {
                        samples += max(0, m.granule - previous)
                    }
                }
                previous = m.granule
            }
        }
        return Double(samples) / 48_000 + flacSeconds
    }

    static func markers(_ folder: URL) -> [Marker] {
        // unreadable is taken as not there here, because this list serves what a recording's status shows and the
        // estimate of the backlog; an upload goes by `closed`, which leaves out no segment
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { $0.hasPrefix("seg-") && $0.hasSuffix(".json") }.compactMap { read(Marker.self, folder.appendingPathComponent($0)) }
            .sorted { $0.n < $1.n }
    }

    /// The closed segments of a recording, in three results (3.1.4): every marker read, or `unreadable` when one
    /// of them is there and cannot be read. The recording is then left as it is: until 3.1.3 a marker that could
    /// not be read left its segment out, and the recording was finished and that segment's audio deleted unsent.
    static func closed(_ folder: URL) -> StoredRead<[Marker]> {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        var out: [Marker] = []
        for name in names where name.hasPrefix("seg-") && name.hasSuffix(".json") {
            switch stored(Marker.self, folder.appendingPathComponent(name)) {
            case .value(let m): out.append(m)
            case .unreadable(let why): return .unreadable(why)
            // gone between the listing and the read
            case .missing: continue
            }
        }
        return .value(out.sorted { $0.n < $1.n })
    }

    /// What became of a recording the app was killed in.
    enum Recovery: Equatable {
        /// Closed and ended as not completed: it is uploaded.
        case recovered
        /// There was nothing to share: the folder is removed.
        case nothing
        /// One of its files is there and cannot be read: nothing was changed, and it is looked at again later.
        case unreadable
    }

    /// A session the app was killed in: the last segment is cut back to its last whole page,
    /// closed, and the session ended as not completed. A recording of several takes (2.0.3) keeps the takes that
    /// start inside what was recovered.
    /// Returns false when there is nothing to share (the folder is then removed), and when one of its files cannot
    /// be read (nothing is changed then).
    @discardableResult
    static func recover(_ folder: URL) -> Bool { recovery(folder) == .recovered }

    /// `recover`, with its three outcomes. A capture file, a marker, a take list or an open segment's audio that is
    /// there and cannot be read leaves the recording as it is (3.1.4); until 3.1.3 it was deleted as one with
    /// nothing to share.
    static func recovery(_ folder: URL) -> Recovery {
        let fm = FileManager.default
        let cap: Capture
        switch stored(Capture.self, folder.appendingPathComponent(capture)) {
        case .value(let c): cap = c
        case .unreadable: return .unreadable
        case .missing:
            try? fm.removeItem(at: folder)
            return .nothing
        }
        guard case .value(let before) = closed(folder), !storedTakes(folder).isUnreadable else { return .unreadable }
        var marks = before
        // a FLAC recording's segments are `.oga` (4.0)
        let flacRate = cap.rate.flatMap { (r: Int) -> Int? in r > 0 ? r : nil }
        let suffix = flacRate == nil ? ".opus" : ".oga"
        let names = (try? fm.contentsOfDirectory(atPath: folder.path)) ?? []
        let open = names.filter { $0.hasSuffix(suffix) }.compactMap { Int($0.dropFirst(4).dropLast(suffix.count)) }
            .filter { n in !marks.contains { $0.n == n } }.sorted()
        // every open segment's audio is read before anything is changed
        var audioOf: [Int: Data] = [:]
        for n in open {
            switch StorageSeam.read(folder.appendingPathComponent(audioName(n, flac: flacRate != nil))) {
            case .value(let d): audioOf[n] = d
            case .unreadable: return .unreadable
            case .missing: continue
            }
        }
        for n in open {
            let audio = folder.appendingPathComponent(audioName(n, flac: flacRate != nil))
            guard let d = audioOf[n] else { continue }
            let (keep, granule) = wholePages(d)
            // a FLAC segment whose whole pages hold no frame (only the header pages, granule 0) is not a segment
            if keep == 0 || (flacRate != nil && granule == 0) {
                try? fm.removeItem(at: audio)
                continue
            }
            if keep < d.count, let h = try? FileHandle(forWritingTo: audio) {
                try? h.truncate(atOffset: UInt64(keep))
                try? h.close()
            }
            // a FLAC segment has no bitrate (0)
            let bitrate: Int? = flacRate != nil ? 0
                : cap.bitrates.flatMap { (b: [Int]) -> Int? in n >= 1 && n <= b.count ? b[n - 1] : nil }
            try? mark(folder, n: n, granule: granule, bitrate: bitrate, rate: flacRate)
        }
        guard case .value(let after) = closed(folder) else { return .unreadable }
        marks = after
        guard let last = marks.last else {
            try? fm.removeItem(at: folder)
            return .nothing
        }
        // a FLAC granule counts samples at the capture rate, and FLAC has no pre-skip
        let ms = flacRate.map { (r: Int) -> Int in Int(max(0, last.granule) * 1000 / Int64(r)) }
            ?? Int(max(0, last.granule - Int64(cap.preSkip)) / 48)
        trimTakes(folder, durationMs: ms)
        try? write(End(durationMs: ms, completed: false), folder.appendingPathComponent(end))
        return .recovered
    }

    /// The length of the whole pages at the start of `d` (each with a valid CRC), and the last
    /// one's granule position.
    static func wholePages(_ d: Data) -> (Int, Int64) {
        let b = [UInt8](d)
        var at = 0, granule: Int64 = 0
        while at + 27 <= b.count, b[at] == 0x4f, b[at + 1] == 0x67, b[at + 2] == 0x67, b[at + 3] == 0x53 {
            let nseg = Int(b[at + 26])
            guard at + 27 + nseg <= b.count else { break }
            let len = b[(at + 27)..<(at + 27 + nseg)].reduce(0) { $0 + Int($1) }
            let end = at + 27 + nseg + len
            guard end <= b.count else { break }
            var page = Data(b[at..<end])
            let crc = (0..<4).reduce(UInt32(0)) { $0 | UInt32(b[at + 22 + $1]) << (8 * $1) }
            page.replaceSubrange(22..<26, with: [0, 0, 0, 0])
            guard OggOpusWriter.crc(page) == crc else { break }
            granule = (0..<8).reduce(Int64(0)) { $0 | Int64(b[at + 6 + $1]) << (8 * $1) }
            at = end
        }
        return (at, granule)
    }
}

/// Incremental SHA-256 to hex.
struct SHA256Hasher {
    private var h = CryptoKit.SHA256()
    mutating func update(_ d: Data) { h.update(data: d) }
    var hex: String { h.finalize().map { String(format: "%02x", $0) }.joined() }
}

/// One recording being shared: Ogg Opus segments (SDK 4.0: Ogg FLAC at the capture rate when `ShareCodec` says so,
/// `.oga` files) written as it runs, into its folder in the outbox, each closed
/// segment handed to the outbox at once. Since 2.0.3 it outlives a take: the process's `ShareRecorder` owns it and
/// calls it under its lock (the capture itself is not thread safe), takes in a row append to the same writer, so the
/// stream, the encoder, the resampler and the segment plan run on across them, and `takes(_:)` keeps their boundaries
/// in `takes.json`.
final class ShareCapture: ShareRecording {
    /// A session that fails or is cancelled is shared only from this long.
    static let minimumPartial: TimeInterval = 2
    /// Folders being written in this process (so the outbox does not take them for crashed).
    static let active = Locked<Set<String>>([])

    let id: String
    let folder: URL
    private let outbox: ContributionOutbox
    /// The count of the learner's changes of mind the recording begins under: its stamp.
    private let consentCount: Int
    /// The session JSON, given the input rate and route (known at the first audio), `take_seq`, `gap_ms_prev` and
    /// whether the recording is FLAC (4.0).
    private let session: (Int, String, Int?, Int?, Bool) -> Data
    /// The recording's place in the install's count of recordings (`begin`), nil when none is kept.
    private var takeSeq: Int?
    private var gapMsPrev: Int?
    /// Ogg Opus, or Ogg FLAC for a capture that is not at 48 kHz while `flags.share_flac` is on (4.0, `ShareCodec`).
    private var writer: (any ShareSegmentWriter)?
    private var segments = 0
    private var failed = false
    /// The bitrate of each segment opened so far (the capture file keeps them for recovery).
    private var bitrates: [Int] = []
    private var preSkip = 0
    private var ended = false
    private var abandoned = false
    /// A write of the recording failed inside the writer's own call (a marker, `capture.json`): the recording ends
    /// when that call returns (section 29).
    private var writeFailed = false
    /// Sharing went off (`discard()`): nothing of the capture is kept.
    private var off = false

    /// False once the capture failed or ended: no take joins it.
    var isAlive: Bool { !failed && !ended }

    init(outbox: ContributionOutbox, consentVersion: String?, consentTextSHA256: String? = nil, modelRevision: String?, backend: String,
         weightsSHA256: String?, modelBuild: String? = nil, consentCount: Int = Contributions.consentCount) {
        self.outbox = outbox
        self.consentCount = consentCount
        id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        folder = outbox.root.appendingPathComponent(id, isDirectory: true)
        let weights = weightsSHA256
        let day = Day.string()
        // the contributor's id, device key and recovery code: read, or made now for a device that has none (the
        // first share). One that is there and cannot be read is not made anew (3.1.4): no recording begins then.
        let contributor = Contributor.id(storage: outbox.storage)
        let key = ContributorKey.key(storage: outbox.storage)?.contributorKey
        let recovery = ContributorKey.recoveryCode(storage: outbox.storage).flatMap { RecoveryCode.hash($0) }
        session = { rate, route, seq, gap, flac in
            ContributionClient.session(modelRevision: modelRevision, backend: backend, weightsSHA256: weights,
                                       consentVersion: consentVersion, contributor: contributor ?? "", day: day,
                                       inputSampleRate: rate, inputRoute: route, contributorKey: key, recoveryHash: recovery,
                                       consentTextSHA256: consentTextSHA256, modelBuild: modelBuild, takeSeq: seq, gapMsPrev: gap,
                                       flac: flac)
        }
        guard contributor != nil, key != nil, recovery != nil else {
            // not alive: nothing is written for it, and no take joins it
            failed = true
            return
        }
        let id = self.id
        Self.active.withLock { _ = $0.insert(id) }
    }

    /// Before the first audio: where the recording stands in this install's count (the session JSON's `take_seq` and
    /// `gap_ms_prev`).
    func begin(takeSeq: Int, gapMsPrev: Int?) {
        guard writer == nil, takeSeq >= 1 else { return }
        self.takeSeq = takeSeq
        self.gapMsPrev = gapMsPrev
    }

    /// The recording's takes so far (two or more), kept in `takes.json` before the joining take's audio is encoded.
    /// A list that cannot be written leaves the earlier one: the audio still joins.
    func takes(_ list: [ShareTake]) {
        guard writer != nil, !failed, !ended else { return }
        // section 29 (SDK 4.0.2): a take list that cannot be written ends the recording, as any failed write of it
        do { try ShareFiles.writeTakes(folder, list) } catch { abandon() }
    }

    func append(_ mono: [Float], rate: Double) throws(RecognizerError) {
        guard !failed, !ended else { return }
        guard Contributions.isActive else { return abandon() }
        if writer == nil {
            // SDK 4.0 (19.3): the form is decided here, at the recording's first audio, for the whole recording
            let flac = ShareCodec.flac(rate: rate, shareFlac: ShareCodec.shareFlac)
            do {
                try StorageProtection.makeFolder(folder)
                // the stamp before anything else is in the folder: a recording without one reads as begun under count 0
                try ShareFiles.write(ShareFiles.Stamp(count: consentCount), folder.appendingPathComponent(ShareFiles.stampFile))
                try ShareFiles.checkWritable()
                try session(Int(rate.rounded()), AudioRoute.current(), takeSeq, gapMsPrev, flac)
                    .write(to: folder.appendingPathComponent(ShareFiles.session), options: StorageProtection.inPlace)
            } catch {
                // section 29: the recording ends at once; with no segment closed nothing of it is kept. The take goes on
                return abandon()
            }
            let folder = self.folder
            if flac {
                // lossless at the capture rate: no resampling, no bitrate ladder, no pre-skip
                let w = try OggFlacWriter(segmentURL: { n in folder.appendingPathComponent(ShareFiles.audioName(n, flac: true)) },
                                          plan: SegmentPlan.seconds, inputRate: rate) { [unowned self] seg in self.closed(seg) }
                writer = w
                guard (try? ShareFiles.write(ShareFiles.Capture(preSkip: 0, bitrates: nil, rate: w.rate),
                                             folder.appendingPathComponent(ShareFiles.capture))) != nil else { return abandon() }
            } else {
                let w = try OggOpusWriter(segmentURL: { n in folder.appendingPathComponent(ShareFiles.name(n)).appendingPathExtension("opus") },
                                          plan: SegmentPlan.seconds, inputRate: rate) { [unowned self] seg in self.closed(seg) }
                // 2.0.1: each segment opens at the ladder's bitrate in force then
                let ladder = outbox.ladder
                w.bitrateForSegment = { (_: Int) -> Int in ladder.bitrate }
                w.onSegmentOpen = { [unowned self] (n: Int, bps: Int) in self.opened(n, bitrate: bps) }
                preSkip = w.preSkip
                writer = w
                guard (try? ShareFiles.write(ShareFiles.Capture(preSkip: w.preSkip, bitrates: []),
                                             folder.appendingPathComponent(ShareFiles.capture))) != nil else { return abandon() }
            }
        }
        guard writer?.inputRate == rate else { return }
        do throws(RecognizerError) {
            try writer?.append(mono)
        } catch {
            // section 29 (SDK 4.0.2): a page that cannot be written ends the recording at once, as a crash would, and the
            // 2.0.1 recovery closes it (`abandon`): the closed segments and the open one's whole pages stay while sharing
            // is on. The take goes on; the next take starts a new recording. Tried before (4.0.1): the failure was thrown
            // to the take, and the recording went on to its end with the pages that could not be written missing
            guard case .storageFailed = error else { throw error }
            return abandon()
        }
        if writeFailed { abandon() }
    }

    /// A segment opened: its bitrate goes to the capture file before any of its audio is on disk.
    private func opened(_ n: Int, bitrate: Int) {
        if bitrates.count == n - 1 { bitrates.append(bitrate) }
        if (try? ShareFiles.write(ShareFiles.Capture(preSkip: preSkip, bitrates: bitrates), folder.appendingPathComponent(ShareFiles.capture))) == nil {
            writeFailed = true
        }
    }

    /// A segment closed: its marker is written, the ladder hears of the outbox's backlog (before the next segment
    /// opens), and the outbox of the segment.
    private func closed(_ seg: OggSegment) {
        segments = seg.n
        do {
            try ShareFiles.mark(folder, n: seg.n, granule: seg.granule, bitrate: seg.bitrate, rate: seg.rate)
        } catch {
            // ends when the writer's call returns (section 29): the writer is in the middle of its page here
            writeFailed = true
            return
        }
        self.outbox.ladder.segmentClosed(backlogSeconds: ShareFiles.backlogSeconds(root: self.outbox.root))
        let outbox = self.outbox
        Task.detached(priority: .utility) { await outbox.poke() }
    }

    /// Ends the capture: the last segment and `end.json`; or nothing kept, when sharing went off,
    /// or a failed or cancelled session is shorter than `minimumPartial` with no segment gone. For a recording of
    /// several takes `completed` is the last take's, and the minimum counts the audio of all of them.
    func finish(completed: Bool) {
        guard !ended else { return }
        ended = true
        guard let writer, !failed, Contributions.isActive, writer.duration > 0,
              completed || writer.duration >= Self.minimumPartial || segments > 0 else { return abandon() }
        do {
            let ms = try writer.finish()
            // the last segment's marker failed inside the writer's call (section 29)
            if writeFailed { return abandon() }
            try ShareFiles.write(ShareFiles.End(durationMs: ms, completed: completed), folder.appendingPathComponent(ShareFiles.end))
        } catch {
            return abandon()
        }
        release()
        Contributions.noteShared()
        let outbox = self.outbox
        Task.detached(priority: .utility) { await outbox.poke() }
    }

    /// Sharing went off (the settings switch, a deletion): the capture ends at once and its folder goes, whatever was
    /// already handed to the outbox.
    func discard() {
        ended = true
        off = true
        abandon()
    }

    func abandon() {
        // once: a capture that failed while it ran is ended later (a recording waits for the next take), when the
        // outbox may already have sent what it kept
        guard !abandoned else { return }
        abandoned = true
        writer?.abandon()
        writer = nil
        failed = true
        // segments already handed over stay with the outbox only while sharing is on
        if segments == 0 || off || !Contributions.isActive {
            try? FileManager.default.removeItem(at: folder)
        } else {
            ShareFiles.recover(folder)
        }
        release()
        let outbox = self.outbox
        Task.detached(priority: .utility) { await outbox.poke() }
    }

    private func release() {
        let id = self.id
        Self.active.withLock { _ = $0.remove(id) }
    }
}
