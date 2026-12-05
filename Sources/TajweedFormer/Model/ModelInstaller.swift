import CryptoKit
import Foundation

/// Where stored files come from: a byte range of a stored file (`layers.zfw.gz`).
protocol ModelFileSource: Sendable {
    /// Bytes `lower...upper` of the stored file `path` (inclusive). May return the whole file when the server
    /// ignores ranges; the installer slices it.
    func bytes(_ path: String, lower: Int64, upper: Int64, size: Int64) async throws(RecognizerError) -> Data
}

/// What one streamed range request did.
struct StreamedRange: Sendable {
    /// The server sent the whole file: it replaced the partial file from its first byte.
    let whole: Bool
    /// The bytes the request wrote to the partial file.
    let written: Int64
    /// SDK 4.0.5 (35.6): the request ended at its stop, a cut of section 35.
    var cut = false
}

/// A source that writes a range to the partial file as its bytes arrive (the CDN), so a connection that ends
/// keeps what it delivered. `started` is told the validator of the answer (its strong ETag, when it has one) and
/// whether the answer is the whole file, before the first byte is written; `received` every piece written.
/// `size` is the whole file's size in the signed manifest: an answer is held to it (SPEC 16.1). `hash` is told every
/// piece as it is written to the partial file (and, for a whole file sent for a range, takes that file's hash once it
/// has taken the partial file's place), so the file's SHA-256 is ready when its last byte is (4.0.1).
/// SDK 4.0.5 (sections 34.4 and 35): `control` holds the request while it runs (its stop, the host its answer was taken
/// on); the source may hedge it (34.4).
protocol StreamingModelFileSource: ModelFileSource {
    func stream(_ path: String, lower: Int64, upper: Int64, size: Int64, validator: String?, into part: URL, hash: PartHasher?,
                control: StreamControl?,
                started: @escaping @Sendable (_ validator: String?, _ whole: Bool) -> Void,
                received: @escaping @Sendable (Int64) -> Void) async throws(RecognizerError) -> StreamedRange
    /// SDK 4.0.1 (28.4): a background round of `path` ended without its next byte, a failed attempt that was no
    /// answer: the source's next attempt of the file goes to its next host.
    func resumeElsewhere(_ path: String)
}

extension StreamingModelFileSource {
    func resumeElsewhere(_ path: String) {}

    /// The request without a control (no split, no lane).
    func stream(_ path: String, lower: Int64, upper: Int64, size: Int64, validator: String?, into part: URL, hash: PartHasher?,
                started: @escaping @Sendable (_ validator: String?, _ whole: Bool) -> Void,
                received: @escaping @Sendable (Int64) -> Void) async throws(RecognizerError) -> StreamedRange {
        try await stream(path, lower: lower, upper: upper, size: size, validator: validator, into: part, hash: hash, control: nil,
                         started: started, received: received)
    }
}

/// What an install did, for analytics (`downloads`) and the host.
struct InstallReport: Sendable, Hashable {
    /// Bytes fetched in this call (a resumed file counts only what was fetched now).
    var downloadedBytes: Int64 = 0
    /// Bytes the profile stores on the server, all files (what a fresh install downloads).
    var profileBytes: Int64 = 0
    /// Decoded bytes the profile keeps on disk.
    var diskBytes: Int64 = 0
    /// At least one file continued a partial download from an earlier launch.
    var resumed = false
    /// Why the accelerator files (CoreML package, keeps, self-test set) are not usable, when they are not; the CPU set
    /// is complete on its own.
    var appleUnavailable: String?
    /// The program was rebuilt on the device from its delta and the CPU weights (QLPD1), not downloaded.
    var programFromDelta = false
    /// Why the delta was not used (the full program was downloaded instead), when it was not.
    var programDeltaFallback: String?
    /// SDK 4.0.5: bytes kept from an earlier call or process that this download used and did not fetch
    /// again (a range a background task brought included).
    var keptBytes: Int64 = 0
    /// A range a background task brought was joined (the system's carrier went on with the download).
    var joinedBackground = false
    /// Bytes the app's own requests fetched in this call (not a background task's).
    var fetchedBytes: Int64 = 0
    /// The download was handed to the background session when the app left (38.4).
    var handed = false
    /// Files that started over, by the reasons of 38.6 (`validator`, `too_long`, `hash`, `other`).
    var restarted: [String: Int] = [:]

    /// A file's own report (one of several fetched together, or the accelerator's files) added to the call's: its bytes,
    /// whether it resumed, and what it continued from (38.8).
    mutating func merge(_ r: InstallReport) {
        downloadedBytes += r.downloadedBytes
        resumed = resumed || r.resumed
        keptBytes += r.keptBytes
        joinedBackground = joinedBackground || r.joinedBackground
        fetchedBytes += r.fetchedBytes
        handed = handed || r.handed
        restarted.merge(r.restarted, uniquingKeysWith: +)
    }
}

/// Counts the bytes of an install for `client.prefetch`'s progress: the stored bytes done (files already on disk, the
/// part of a file kept from an earlier run, every piece as it arrives) and the total of the CPU set.
/// 4.0.1: several files arrive at once, each from its own task, so two counts can be made in one order and told in the
/// other. A count is told only when no later one has been told already: the listener sees the counts in the order
/// they were made, never a step back that is not one (a file that starts again).
final class ProgressMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var done: Int64 = 0
    private var total: Int64 = 0
    /// The number of the last count made, and of the last one told.
    private var made: UInt64 = 0
    private let telling = NSLock()
    private var told: UInt64 = 0
    private let report: @Sendable (Int64, Int64) -> Void

    init(_ report: @escaping @Sendable (Int64, Int64) -> Void) { self.report = report }

    func start(total t: Int64) {
        lock.lock()
        total = t
        done = 0
        lock.unlock()
    }

    func add(_ n: Int64) {
        lock.lock()
        done = max(0, min(total, done + n))
        made += 1
        let d = done, t = total, number = made
        lock.unlock()
        telling.lock()
        defer { telling.unlock() }
        guard number > told else { return }
        told = number
        report(d, t)
    }
}

/// The SHA-256 of a partial file, made as its bytes are written (4.0.1): the transport hands it every piece it writes,
/// in order, so the file's hash is ready when its last byte is, and the file is not read again after it. A resume
/// hashes the bytes already on disk (`resuming`). A whole file that the server sends for a range is hashed by a
/// hasher of its own, which this one takes over when that file takes the partial file's place (`take`). A partial file
/// that is emptied starts the hash again (`restart`). Should a write ever not follow the bytes hashed so far (bytes
/// that arrived in another way), the hash is not trusted, and the file is read from disk once at the end, as before
/// 4.0.1: the bytes on disk are what is checked, in every case.
///
/// SDK 4.0.5: the bytes kept on disk are hashed beside the transfer, on a thread of the hasher's
/// own, never before the first request. Pieces written meanwhile are only noted (they follow on disk), and that thread
/// reads them too until it has caught up; from then on each piece is hashed as it is written. `digest` waits for it.
/// Until 4.0.5 `resuming` read the kept bytes whole before the file's first request.
final class PartHasher: @unchecked Sendable {
    private let lock = NSCondition()
    private var sha = SHA256()
    private var count: Int64 = 0
    private var broken = false
    /// The end of the bytes on disk the hash covers once it has caught up (while a thread reads the kept ones).
    private var written: Int64 = 0
    private var catchingUp = false
    /// Changed by `take` and `restart`: a catch-up of an earlier state stops.
    private var generation = 0

    /// For tests: files whose SHA-256 was read from disk at the end (the hash made as they arrived was not usable), and
    /// bytes of partial files read to resume a hash.
    static let readAgain = Locked(0)
    static let resumedBytes = Locked<Int64>(0)
    /// For tests: run on the catch-up's thread before it reads a byte (a test holds it there).
    static let beforeCatchUp = Locked<(@Sendable () -> Void)?>(nil)

    init() {}

    /// The hasher of the partial file `part`, whose first `have` bytes are on disk: those are hashed on a thread of the
    /// hasher's own, beside the transfer.
    static func resuming(_ part: URL, have: Int64) -> PartHasher {
        let h = PartHasher()
        guard have > 0 else { return h }
        h.written = have
        h.catchingUp = true
        let thread = Thread { h.catchUp(part, kept: have, generation: 0) }
        thread.name = "part-hash"
        thread.qualityOfService = .utility
        thread.start()
        return h
    }

    /// Reads and hashes the file from the bytes hashed so far up to `written`, until it has caught up.
    private func catchUp(_ part: URL, kept: Int64, generation gen: Int) {
        Self.beforeCatchUp.withLock { $0 }?()
        let fh = try? FileHandle(forReadingFrom: part)
        defer { try? fh?.close() }
        var read: Int64 = 0
        while true {
            lock.lock()
            guard generation == gen, catchingUp else {
                lock.unlock()
                return
            }
            let from = count, target = written
            if from >= target {
                // counted before `digest` can go on
                Self.resumedBytes.withLock { $0 += min(read, kept) }
                catchingUp = false
                lock.broadcast()
                lock.unlock()
                return
            }
            lock.unlock()
            var piece: Data?
            if let fh {
                try? fh.seek(toOffset: UInt64(from))
                piece = try? fh.read(upToCount: Int(min(target - from, 4 << 20)))
            }
            lock.lock()
            guard generation == gen else {
                lock.unlock()
                return
            }
            guard let piece, !piece.isEmpty else {
                broken = true
                catchingUp = false
                lock.broadcast()
                lock.unlock()
                return
            }
            sha.update(data: piece)
            count += Int64(piece.count)
            read += Int64(piece.count)
            lock.unlock()
        }
    }

    /// Bytes written at `offset` of the file: hashed when they follow the bytes hashed so far (noted, while the kept
    /// bytes are read, when they follow the bytes on disk).
    func append(_ bytes: UnsafeRawBufferPointer, at offset: Int64) {
        lock.lock()
        defer { lock.unlock() }
        guard !broken else { return }
        if catchingUp {
            guard offset == written else {
                broken = true
                catchingUp = false
                lock.broadcast()
                return
            }
            written += Int64(bytes.count)
            return
        }
        guard offset == count else {
            broken = true
            return
        }
        sha.update(bufferPointer: bytes)
        count += Int64(bytes.count)
        written = count
    }

    func append(_ data: Data, at offset: Int64) {
        data.withUnsafeBytes { append($0, at: offset) }
    }

    /// The file is now the one `other` hashed (a whole file in the partial file's place).
    func take(_ other: PartHasher) {
        other.lock.lock()
        while other.catchingUp { other.lock.wait() }
        let (s, n, b) = (other.sha, other.count, other.broken)
        other.lock.unlock()
        lock.lock()
        generation += 1
        catchingUp = false
        (sha, count, broken, written) = (s, n, b, n)
        lock.broadcast()
        lock.unlock()
    }

    /// The partial file was emptied: its hash starts again.
    func restart() {
        lock.lock()
        generation += 1
        catchingUp = false
        (sha, count, broken, written) = (SHA256(), 0, false, 0)
        lock.broadcast()
        lock.unlock()
    }

    /// The size and lowercase hex SHA-256 of `part`: from the bytes hashed as they were written, when they are every
    /// byte the file holds; else read from the file. Waits for the kept bytes' thread to catch up.
    func digest(of part: URL) throws(RecognizerError) -> (Int64, String) {
        lock.lock()
        while catchingUp { lock.wait() }
        let usable = !broken && count == ModelInstaller.sizeOnDisk(part)
        let (s, n) = (sha, count)
        lock.unlock()
        if usable { return (n, s.finalize().map { String(format: "%02x", $0) }.joined()) }
        Self.readAgain.withLock { $0 += 1 }
        return try ModelManifest.digest(part)
    }
}

/// Hands an install's progress to whoever listens now. An install reports to it from its start; a listener that comes
/// later (`client.prefetch` called while the launch's own update check is already downloading) is told at once where
/// the install stands, and then every step. One listener at a time; the last report is forgotten when the install ends.
final class ProgressRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var listener: (@Sendable (Int64, Int64) -> Void)?
    private var last: (done: Int64, total: Int64)?

    /// Sets (or, with nil, removes) the listener. A running install's last report goes to a new listener at once.
    func listen(_ l: (@Sendable (Int64, Int64) -> Void)?) {
        lock.lock()
        listener = l
        let now = last
        lock.unlock()
        if let l, let now { l(now.done, now.total) }
    }

    func report(_ done: Int64, _ total: Int64) {
        lock.lock()
        last = (done, total)
        let l = listener
        lock.unlock()
        l?(done, total)
    }

    /// The install is over (finished or failed).
    func ended() {
        lock.lock()
        last = nil
        lock.unlock()
    }
}

/// Brings a profile of a model folder onto disk: every file by HTTP Range into `<stored path>.part` (resumable across
/// launches), checked against the stored size and SHA-256. A plain file (the manifest's plain rule: calibration,
/// self-test clips) is inflated when stored gzip and checked against the decoded size and SHA-256. An encrypted file
/// (`qle1`, SDK 4.0) is the CDN form: its `.part` is ciphertext, resumed and held to the manifest's size and SHA-256 of
/// the CDN form like any file (SPEC 16), then the Core installs it to this device's form (`install`), which checks the
/// plaintext's SHA-256 inside the Core, and the CDN form is deleted; no plaintext model file is ever written. Any
/// mismatch deletes what was fetched and retries once.
///
/// CPU first: `install` brings the CPU set (the exact engine runs from it alone), then, only when the profile asks for
/// them, the accelerator files. The SDK's own first install asks for the CPU set only; the promotion pipeline fetches
/// the accelerator files later with `installAccelerator`, after the first session, on whatever network the device has.
/// SDK 4.0.2 (SPEC 16.7, one request per file): a model file is asked whole, with one GET, and read as a stream (hashed
/// as it arrives, written to its partial file, counted as progress); a Range only resumes a transfer that was cut, from
/// the first byte not on disk to the end, with the answer's validator as `If-Range`. A background task is one per file
/// too, the rest of it. What a 4.0.1 install left (a partial file, its validator, ranges a background task kept beside
/// it, tasks of 4.0.1's ranges still on their way) is completed: a kept range is joined at its first byte, so the
/// app's request before it ends there (`bytes=N-M`), and no byte of it is asked again.
/// Tried before (to 4.0.1): fixed ranges of `rangeSize` (8 MiB) one after another, and the background session's
/// tasks one per range: about 32 requests for an install of the default context's CPU set and the Core ML build,
/// where one per file is 11 (SDK 3.1.4).
struct ModelInstaller: Sendable {
    let source: any ModelFileSource
    let freeSpace: @Sendable (URL) -> Int64
    /// Told the bytes of the CPU set as they are done, when a caller wants progress.
    var meter: ProgressMeter?
    /// The pauses before a file's download is taken up again after a failure of the network, one per retry.
    let retryPauses: [TimeInterval]
    /// The background transport of this install, when it has one (iOS): see `BackgroundDownloads.swift`.
    var background: BackgroundPlan?
    /// SDK 4.0: the Core's install of one encrypted file whose CDN form is on disk and verified (CDN form to device
    /// form, `qlc_install`). Without it an encrypted file cannot be installed.
    var install: EncryptedInstall?
    /// SDK 4.0.5 (section 35): the switch and its share for the CPU set's download, read at its start; nil: no split and
    /// no count (the accelerator files, one more file, a source without hosts).
    var split: SplitPlan?
    /// The CPU set's download of this install, while it runs (`install`).
    private(set) var download: SplitDownload?
    /// SDK 4.0.5 (STEERING_40 34.9.1): told the host (its name) that brought the last byte of a file whose SHA-256 is
    /// wrong at its end (`bad_body`, once per such file). A file of two hosts in the switch's share is section 35.7's.
    var badBody: (@Sendable (_ host: String) -> Void)?
    /// SDK 4.0.5: the partial files' sizes when the download began (by path), so `resumed` and the kept
    /// bytes count what an earlier call or process left, never a file this call began and took up again after the app
    /// came back. Nil: every partial file on disk counts (as to 4.0.4).
    var keptAtStart: [String: Int64]?
    /// SDK 4.0.5 (38.8): told when a request of this install brings its first byte (`resume_ms` of the start's resume).
    var firstByte: (@Sendable () -> Void)?
    /// SDK 4.0.5 (38.5 item 2): awaited before the Core installs a file: the lease asked beside the transfer (the Core
    /// installs nothing without the build's key). It throws the lease's failure. SDK 4.1.0: also the wait for a take
    /// on the model in use to end (`ProtectedRuntime.awaitNoTake`).
    var beforeInstall: InstallGate?
    /// SDK 4.1.0: told every byte this install brings (what `InstallReport.downloadedBytes` counts), also when it fails,
    /// so a failed download says what it fetched.
    var fetched: Locked<Int64>?
    /// SDK 4.1.0: the Core installs nothing: each encrypted file's CDN form is kept on disk, whole and verified, and a
    /// later install of the same files (this flag off) hands them to the Core without a download. An update's download
    /// runs so while the build in use holds the Core's lease; its installs come after, in one window under its own
    /// lease (`ProtectedRuntime.underLease`).
    var holdInstalls = false
    /// SDK 4.1.0: whether a CDN form the Core refuses as damaged is downloaded once more. Not in an
    /// update's window: the Core's refusal there is the trial's outcome (44.4), and the window makes no download.
    var redownloadRefused = true

    /// The partial files in `folder` and their sizes (for `keptAtStart`); a whole file on its way beside one counts for it
    /// (`takeBeside`).
    static func partials(in folder: URL) -> [String: Int64] {
        let all = (FileManager.default.enumerator(atPath: folder.path)?.allObjects as? [String]) ?? []
        var out: [String: Int64] = [:]
        for name in all where name.hasSuffix(".part") {
            let part = folder.appendingPathComponent(name)
            let whole = HTTPClient.wholeFile(beside: part)
            let n = FileManager.default.fileExists(atPath: whole.path) ? sizeOnDisk(whole) : sizeOnDisk(part)
            if n > 0 { out[String(name.dropLast(5))] = n }
        }
        return out
    }

    /// The rule of every TajweedFormer SDK (3.1.5): at most five retries per file in one call, after 1, 2, 4, 8 and
    /// 16 seconds.
    static let standardRetryPauses: [TimeInterval] = [1, 2, 4, 8, 16]

    init(source: any ModelFileSource,
                freeSpace: @escaping @Sendable (URL) -> Int64 = { ModelInstaller.defaultFreeSpace($0) },
                retryPauses: [TimeInterval] = ModelInstaller.standardRetryPauses) {
        self.source = source
        self.freeSpace = freeSpace
        self.retryPauses = retryPauses
    }

    /// The longest a round of `fromFirstByte` waits for its tasks, in seconds (a round while the app is away has no
    /// limit of its own: the app is suspended, and the round ends with the tasks or with the app's return).
    static let roundLimit = Locked<TimeInterval>(15 * 60)

    /// SDK 4.0.5: the most bytes one background task asks for (`PIECE`, 64 MiB; tests set less).
    static let pieceBytes = Locked<Int64>(Int64(ContinuityRules.piece))

    /// Starts a task for every stretch of `file` from `first` on that is neither kept beside its partial file nor on
    /// its way already (`pending`: the names of the tasks that have not ended): the rest of the file, cut where a range
    /// a 4.0.1 task kept, or a task still on its way, begins (SPEC 16.7), and (SDK 4.0.5, contract 38.4) in pieces of at
    /// most 64 MiB, so a task the system cuts in the background costs one piece at most. `validator` is sent as
    /// If-Range only with the open-ended resume of the partial file (from `first` to the end, 16.2); every other piece
    /// sends its Range alone (the size and the SHA-256 decide). How many, or nil when no request can be made now (no
    /// token).
    private func hand(_ plan: BackgroundPlan, _ file: ModelManifest.File, _ filePart: URL, from first: Int64, validator: String?,
                      pending: Set<String>) async -> Int? {
        let held = BackgroundRange.kept(beside: filePart)
        let onTheirWay = pending.compactMap { BackgroundRange(key: $0) }.filter { $0.folder == plan.folder && $0.path == file.path }
        var lower = first
        var started = 0
        while lower < file.size {
            if let range = held.first(where: { $0.lower == lower }) {
                lower += max(1, Self.sizeOnDisk(range.file))
                continue
            }
            if let task = onTheirWay.first(where: { $0.lower <= lower && lower <= $0.upper }) {
                lower = task.upper + 1
                continue
            }
            let nextKept = held.first(where: { $0.lower > lower })?.lower ?? file.size
            let nextTask = onTheirWay.filter { $0.lower > lower }.map { $0.lower }.min() ?? file.size
            let upper = min(min(nextKept, nextTask), lower + Self.pieceBytes.withLock { $0 }) - 1
            let ifRange = lower == first && upper == file.size - 1 ? validator : nil
            guard let request = await plan.request(file.path, lower, upper, file.size, ifRange) else { return nil }
            plan.transport.start(request, key: BackgroundRange(folder: plan.folder, path: file.path, lower: lower, upper: upper, size: file.size).key)
            started += 1
            lower = upper + 1
        }
        return started
    }

    /// Hands what is left of an install to the background transport: the rest of `f` from `first` on, and the rest of
    /// every file that comes after it, in pieces (`hand`). SDK 4.0.5: a file that has begun is handed
    /// from its partial file's end with its validator too (to 4.0.4 it was left to its turn, so the app's next return
    /// found it where it stood). How many tasks were started.
    private func handOver(_ plan: BackgroundPlan, _ f: ModelManifest.File, part: URL, from first: Int64, in folder: URL) async -> Int {
        let pending = await plan.transport.pending(prefix: BackgroundRange.prefix(folder: plan.folder))
        // unreadable is taken as not there here, because a range without a validator is asked for with the range
        // alone (SPEC 16.2), and an answer that is not the same file costs at most the bytes of this download
        let validator = first > 0 ? (try? String(contentsOf: Self.validatorFile(part), encoding: .utf8)) : nil
        guard var started = await hand(plan, f, part, from: first, validator: validator, pending: pending) else { return 0 }
        for other in plan.later.withLock({ $0 }) where !Self.present(other, in: folder) {
            let otherPart = BackgroundRange.part(folder, other.path)
            // 4.0.1: a file that came whole beside the one in hand (`ensureAll`) waits for the Core as its verified CDN
            // form: nothing of it is asked for again
            guard Self.sizeOnDisk(folder.appendingPathComponent(other.path)) != other.size else { continue }
            let have = Self.sizeOnDisk(otherPart)
            guard have < other.size else { continue }
            let otherValidator = have > 0 ? (try? String(contentsOf: Self.validatorFile(otherPart), encoding: .utf8)) : nil
            guard let more = await hand(plan, other, otherPart, from: have, validator: otherValidator, pending: pending) else { break }
            started += more
        }
        return started
    }

    /// Hands what is left of an install to the background transport and waits (`handOver`). It waits until every
    /// task has ended. It ends sooner when the app is back: for `whenLeaving` (4.0.2) the tasks go on, and the loop waits
    /// for each at its first byte (`adopt`); for `fromFirstByte` (when the app left during the round and is back) they
    /// are cancelled. It ends too when a round of `fromFirstByte` has taken `roundLimit`, and when a refusal that stops
    /// the model has arrived; then the tasks that have not ended are cancelled, each abandoned whole (a background task's
    /// bytes are the system's until it ends), and counted. What ended well is kept beside the partial files, and the
    /// installer's loop joins it.
    /// When the CALL is cancelled the round ends at once and cancels nothing: what was handed to the system runs
    /// on, and the next call joins what it brought.
    private func backgroundRound(_ plan: BackgroundPlan, _ f: ModelManifest.File, part: URL, from have: Int64, in folder: URL) async {
        let started = await handOver(plan, f, part: part, from: have, in: folder)
        // 4.0.2: tasks still on their way from before (adopted at an earlier return) are waited for as the new ones are
        let waiting = await plan.transport.pending(prefix: BackgroundRange.prefix(folder: plan.folder))
        guard started > 0 || !waiting.isEmpty else { return }
        SDKLatest.debugOnly("model download: \(started) ranges handed to the background session (\(plan.policy.rawValue)), from byte \(have) of \(f.path)")
        let prefix = BackgroundRange.prefix(folder: plan.folder)
        let began = Date()
        let limit = Self.roundLimit.withLock { $0 }
        var wasAway = plan.handOver.isAway
        var why = "every task ended"
        while true {
            // the call was cancelled: the foreground part ends here, and what was handed to the system runs on
            if Task.isCancelled { return }
            if plan.stopped() != nil {
                why = "a refusal stopped the model"
                break
            }
            if await plan.transport.pending(prefix: prefix).isEmpty { break }
            let away = plan.handOver.isAway
            if plan.policy == .whenLeaving, !away {
                // SDK 4.0.2: the tasks are kept, not cancelled: the app waits for each at its first byte (`adopt`), so
                // what they fetched is never fetched again. To 4.0.1 they were cancelled here, and what a task had
                // fetched was lost (at most a range of 8 MiB each; a whole file's rest with one task per file)
                SDKLatest.debugOnly("model download: the app is back; the background session's tasks go on and are waited for")
                return
            }
            if plan.policy == .fromFirstByte {
                if wasAway, !away {
                    why = "the app is back"
                    break
                }
                if Date().timeIntervalSince(began) > limit {
                    why = "the round's time is up"
                    break
                }
            }
            wasAway = away
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        let left = await plan.transport.cancel(prefix: prefix)
        if !left.isEmpty { plan.abandoned(left.count) }
        SDKLatest.debugOnly("model download: back from the background session (\(why)), \(left.count) of \(started) ranges had not ended and were given up")
    }

    // MARK: the hand-over when the app resigns (`whenResigning`, for the measurement)

    /// The range files kept beside the partial files of `f` and of the files after it.
    private func keptFiles(_ plan: BackgroundPlan, _ f: ModelManifest.File, in folder: URL) -> [URL] {
        ([f] + plan.later.withLock { $0 }).flatMap { BackgroundRange.kept(beside: BackgroundRange.part(folder, $0.path)).map { $0.file } }
    }

    /// The app has resigned (or is away): the ranges of `f` from `first` on, and of the files after it, become the
    /// background's. The first time since the app was last active, what marks the tasks as out is noted.
    private func handResigned(_ plan: BackgroundPlan, _ f: ModelManifest.File, part: URL, from first: Int64, in folder: URL) async {
        let since = plan.handOver.leavings - (plan.handOver.isAway ? 1 : 0)
        let before = Set(keptFiles(plan, f, in: folder).map { $0.path })
        plan.out.withLock { (o: inout BackgroundPlan.Out?) in
            if o == nil { o = BackgroundPlan.Out(since: since, keptBefore: before) }
        }
        let started = await handOver(plan, f, part: part, from: first, in: folder)
        SDKLatest.debugOnly("model download: the app resigned: \(started) ranges handed to the background session (whenResigning), from byte \(first) of \(f.path)")
    }

    /// The app is active again while tasks are out. When it has been in the background meanwhile, this is a
    /// return: the tasks that have not ended are cancelled, each abandoned whole, and what ended is joined by the
    /// loop. When it has not (Control Center, a banner, an alert), the tasks were made for nothing: they are
    /// cancelled, and what they fetched is dropped and counted; the app's own request was never cut, so nothing it
    /// fetched is lost.
    private func takeBack(_ plan: BackgroundPlan, _ f: ModelManifest.File, in folder: URL) async {
        let prefix = BackgroundRange.prefix(folder: plan.folder)
        let out = plan.out.withLock { (o: inout BackgroundPlan.Out?) -> BackgroundPlan.Out? in
            defer { o = nil }
            return o
        }
        guard let out, out.since == plan.handOver.leavings else {
            let left = await plan.transport.cancel(prefix: prefix)
            if !left.isEmpty { plan.abandoned(left.count) }
            SDKLatest.debugOnly("model download: the app is back from the background: \(left.count) ranges had not ended and were given up")
            return
        }
        var bytes = await plan.transport.received(prefix: prefix)
        let left = await plan.transport.cancel(prefix: prefix)
        for file in keptFiles(plan, f, in: folder) where !out.keptBefore.contains(file.path) {
            bytes += Self.sizeOnDisk(file)
            try? FileManager.default.removeItem(at: file)
        }
        plan.dropped(left.count, bytes)
        SDKLatest.debugOnly("model download: the app is active again without having been in the background: \(left.count) background tasks cancelled, "
            + "\(bytes) bytes they had fetched are dropped (fetched twice)")
    }

    /// The longest a task the app waits for (`adopt`) may go without a byte before it is cancelled and the app fetches its
    /// bytes itself, in seconds: SDK 4.0.5, 16.2's 30 s (to 4.0.4, 60 s).
    static let stallLimit = Locked<TimeInterval>(Double(ContinuityRules.stallMs) / 1000)
    /// SDK 4.0.5: a task the app finds out when it is active again (or at the Client's start) must
    /// bring a byte within this, seconds, or it is cancelled and its stretch fetched in the foreground at once (a task
    /// made in the background may be held by the system). To 4.0.4 the app waited up to 60 s for it.
    static let probeLimit = Locked<TimeInterval>(Double(ContinuityRules.probeMs) / 1000)

    /// SDK 4.0.2 (SPEC 16.7): the app waits for the background task `task`, which begins at the partial file's next
    /// byte, and the loop joins what it brings. The wait ends when its range is kept, when it has ended without it
    /// (the app fetches those bytes itself), when the app leaves (the round takes over, `whenLeaving`), when a refusal
    /// stopped the model, and when the task has brought no byte for `stallLimit`: it is then cancelled (counted as
    /// abandoned) and the app fetches the bytes. A cancelled call ends the wait at once and cancels no task.
    private func adopt(_ plan: BackgroundPlan, _ task: BackgroundRange, part: URL) async throws(RecognizerError) {
        var seen: Int64 = -1
        var since = Date()
        let stall = Self.stallLimit.withLock { $0 }
        let probe = Self.probeLimit.withLock { $0 }
        // the probe first: no byte yet in this wait (the count the task had when the wait began is not one)
        var moved = false
        SDKLatest.debugOnly("model download: waiting for the background task of \(task.path) from byte \(task.lower)")
        while true {
            if Task.isCancelled { throw .cancelled }
            if plan.stopped() != nil { return }
            if BackgroundRange.kept(beside: part).contains(where: { $0.lower == task.lower }) { return }
            if plan.policy == .whenLeaving, plan.handOver.isAway { return }
            guard await plan.transport.pending(prefix: task.key).contains(task.key) else {
                // the session can list a task as ended a moment before its delegate has placed its file (a task an
                // earlier process started is not in this launch's own count): a short look again before the app asks
                for _ in 0..<20 where !BackgroundRange.kept(beside: part).contains(where: { $0.lower == task.lower }) {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
                return
            }
            let now = await plan.transport.received(prefix: task.key)
            let limit = moved ? stall : probe
            if now != seen {
                if seen >= 0 { moved = true }
                seen = now
                since = Date()
            } else if Date().timeIntervalSince(since) > limit {
                let left = await plan.transport.cancel(prefix: task.key)
                if !left.isEmpty { plan.abandoned(left.count) }
                SDKLatest.debugOnly("model download: the background task of \(task.path) brought no byte for \(limit) s and was given up")
                return
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    /// The bytes from `have` on are the background's: waits until the range that starts there is kept (true), or
    /// until the app is active again, every task has ended, or a refusal has stopped the model (false). A cancelled
    /// call ends the wait at once and cancels no task.
    private func awaitBackground(_ plan: BackgroundPlan, _ part: URL, at have: Int64) async throws(RecognizerError) -> Bool {
        let prefix = BackgroundRange.prefix(folder: plan.folder)
        while true {
            if Task.isCancelled { throw .cancelled }
            if plan.stopped() != nil {
                _ = await plan.transport.cancel(prefix: prefix)
                return false
            }
            if BackgroundRange.kept(beside: part).contains(where: { $0.lower == have }) { return true }
            if plan.handOver.isActive { return false }
            if await plan.transport.pending(prefix: prefix).isEmpty {
                // a task's file is placed before the task counts as ended
                return BackgroundRange.kept(beside: part).contains { $0.lower == have }
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    /// Joins the range kept for the byte the partial file ends at, when there is one: its bytes are appended and
    /// the kept file is removed. The bytes joined, or nil when no range is kept for that byte. A kept range that
    /// does not fit (it would pass the file's end) is removed and not joined.
    private func join(_ part: URL, at have: Int64, size: Int64, hash: PartHasher) throws(RecognizerError) -> Int64? {
        guard let range = BackgroundRange.kept(beside: part).first(where: { $0.lower == have }) else { return nil }
        defer { try? FileManager.default.removeItem(at: range.file) }
        let length = Self.sizeOnDisk(range.file)
        guard length > 0, have + length <= size else { return nil }
        do {
            // SDK 4.0.2: a kept range may be the rest of a whole file (one task per file, SPEC 16.7): it is copied a
            // piece at a time, never read whole into memory
            let input = try FileHandle(forReadingFrom: range.file)
            defer { try? input.close() }
            let h = try FileHandle(forWritingTo: part)
            defer { try? h.close() }
            try h.truncate(atOffset: UInt64(have))
            try h.seek(toOffset: UInt64(have))
            var at = have
            while let piece = try input.read(upToCount: 1 << 20), !piece.isEmpty {
                try h.write(contentsOf: piece)
                hash.append(piece, at: at)
                at += Int64(piece.count)
            }
            try h.synchronize()
            guard at == have + length else { throw RecognizerError.storageFailed("a kept range changed while it was joined") }
            SDKLatest.debugOnly("model download: joined \(length) bytes that the background session fetched, at byte \(have) of \(part.lastPathComponent)")
        } catch {
            throw .storageFailed("cannot join a range to \(part.lastPathComponent): \(error.localizedDescription)")
        }
        return length
    }

    /// The partial file and everything kept beside it: its validator, its ranges (`.r<byte>`), its refetches (`.v<byte>`),
    /// a whole file on its way.
    static func removeWorkingFiles(of part: URL) {
        let fm = FileManager.default
        let dir = part.deletingLastPathComponent()
        let stem = part.lastPathComponent
        try? fm.removeItem(at: part)
        for name in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where name.hasPrefix(stem + ".") {
            try? fm.removeItem(at: dir.appendingPathComponent(name))
        }
    }

    /// The validator of a partial file, kept beside it: the strong ETag of the answer that started it.
    static func validatorFile(_ part: URL) -> URL { URL(fileURLWithPath: part.path + ".etag") }

    /// SDK 4.0.5 (38.6, vector `beside_after_validator_change`): a whole file that was arriving beside the partial file
    /// when an earlier process ended (a 200 to the resume: the file changed on its host) takes the partial file's place.
    /// The partial file's bytes were of the file before it changed and go; the ones that arrived go on under the whole
    /// file's validator, which was kept when it began. True when it did (the file started over, `restarted.validator`).
    static func takeBeside(_ part: URL) -> Bool {
        let fm = FileManager.default
        let whole = HTTPClient.wholeFile(beside: part)
        guard fm.fileExists(atPath: whole.path) else { return false }
        try? fm.removeItem(at: part)
        if (try? fm.moveItem(at: whole, to: part)) == nil {
            try? fm.removeItem(at: whole)
            fm.createFile(atPath: part.path, contents: nil)
        }
        return true
    }

    /// The size of a file on disk now (not a value the URL remembers); 0 when it is not there.
    static func sizeOnDisk(_ file: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// One failed attempt of a file: it counts against the tries the file has in this call, and its pause is waited
    /// before the next (SPEC 16.2: at most `retryPauses.count` times per file and call; an attempt that brought no
    /// new byte counts like any other; progress does not start the count again). When the tries are used up, or
    /// the call is cancelled (which also ends a pause at once), `failure` is thrown.
    private func afterFailedAttempt(_ failure: RecognizerError, _ retries: inout Int) async throws(RecognizerError) {
        guard retries < retryPauses.count, !Task.isCancelled else { throw failure }
        let pause = retryPauses[retries]
        retries += 1
        do {
            try await Task.sleep(nanoseconds: UInt64(max(0, pause) * 1_000_000_000))
        } catch {
            // cancelled while it waited: the wait ends at once
            throw failure
        }
    }

    /// Whether a failure of a file's request is one that the file is resumed after (SPEC 16.2): no answer, a
    /// connection that ends, a stall, a 5xx (`offline`), and an answer that said success and was not the file
    /// (`updateDeferred`, from `CloudError.badAnswer`). Everything else is asked once: a refusal, a redirect, a
    /// storage error.
    static func isResumed(_ failure: RecognizerError) -> Bool {
        switch failure {
        case .offline, .updateDeferred: return true
        default: return false
        }
    }

    /// The rest of a stored file from a source that writes to disk as bytes arrive: in one request, from the first byte
    /// not on disk to the end (SPEC 16.7), appended to the one partial file. A failed attempt keeps what it delivered and
    /// the file is resumed from what is on disk after a pause (`afterFailedAttempt`, `isResumed`). An attempt that ends without
    /// an error and without a new byte is a failed attempt too: nothing here asks again without a count and a
    /// pause.
    /// The partial file's validator: the strong ETag of the answer that started it is kept beside it and sent as
    /// `If-Range` with every later range; when the server then sends the whole file (a 200), it takes the partial
    /// file's place once all of it has arrived. What removes the partial file, and nothing else does (SPEC 16.1):
    /// a 416 (the stored bytes run past the server's file: the file starts again, as one of its tries), a partial
    /// file larger than the manifest's size (`fetch`, before this is called), and a file of the full size whose
    /// SHA-256 is not the manifest's (the caller, after this returns).
    ///
    /// With a background transport (iOS): a range that a background task finished is joined when the partial file
    /// reaches its first byte, and no foreground request asks for bytes a kept range holds or a task on its way will
    /// bring (4.0.2: the app waits for such a task, `adopt`). While the app is away (policy `whenLeaving`) no request is
    /// made by the app itself: what is left is handed to the background session (`backgroundRound`), and handed again
    /// when a round ended without the next byte while the app is still away; such a round is a failed attempt. When the app leaves during a request, the request ends where
    /// it stands (what it wrote stays; the next byte is where the background ranges begin, so no byte is written
    /// twice).
    /// Policy `whenResigning` (the measurement's second hand-over moment): when the app resigns, the ranges after
    /// the one the app is fetching are handed over (`handResigned`), and the app's request goes on to the end of
    /// its range; `theirs` is the first byte that is the background's from then on. The app fetches nothing past
    /// it while the tasks are out: it waits for them (`awaitBackground`), and takes the download back when the app
    /// is active again (`takeBack`).
    /// Tried before (the first candidate, never released): one hand-over per leaving. A range that was missing
    /// after the round was then asked for by the app itself, and each such request was ended at once because the
    /// app was away, until the tries were used up: the call failed on a working network.
    ///
    /// 4.0.1: every piece written is told to `hash` (the file's SHA-256 as it arrives). `yieldWhenAway`: a file fetched
    /// beside others (`ensureAll`, policy `whenLeaving`) does not hand itself over when the app leaves: it ends where
    /// it stands (false), and the install goes on one file at a time, which hands what is left over as before. True:
    /// all of the file is on disk.
    ///
    /// SDK 4.0.5 (section 35): `split`, the split file's session. Its request to the end of the file is the decide's; when
    /// the decide cuts it, it ends at its byte (no failure, no pause), and the loop waits for the decide's ranges before it
    /// goes on. A range is kept in its own file beside the partial file and joined when the partial file reaches its first
    /// byte, with or without a background plan. A remainder the decide asks to resume is 16.2's resume (its pause and its
    /// count); a remainder the decide gave to another range is not.
    private func stream(_ streaming: any StreamingModelFileSource, _ f: ModelManifest.File, part: URL, from start: Int64,
                        hash: PartHasher, yieldWhenAway: Bool = false, split: SplitSession? = nil,
                        report: inout InstallReport, meter: ProgressMeter?) async throws(RecognizerError) -> Bool {
        let fm = FileManager.default
        let kept = Self.validatorFile(part)
        let folder = URL(fileURLWithPath: String(part.path.dropLast((f.path + ".part").count)), isDirectory: true)
        var have = start
        var retries = 0
        // SDK 4.0.5: the requests of this file whose remainder the decide carried itself (bounded, so nothing loops)
        var carried = 0
        // `fromFirstByte`: its one round for this file was made
        var handed = false
        // `whenResigning`: the first byte of this file that is the background's while its tasks are out
        var theirs: Int64?
        if let plan = background, plan.policy == .whenResigning, plan.out.withLock({ $0 != nil }) {
            if plan.handOver.isActive {
                // the app became active again between two files
                await takeBack(plan, f, in: folder)
            } else {
                // the tasks are out since an earlier file: what is left of this file is the background's as well
                await handResigned(plan, f, part: part, from: have, in: folder)
                theirs = have
            }
        }
        while have < f.size {
            // a refusal that stops the model has arrived (a background task may have met it): no further request
            if let stop = background?.stopped() { throw stop }
            // SDK 4.0.5 (35.3 item 3): a refusal a range of section 35 got is the call's answer
            if let refusal = split?.refusal { throw refusal.recognizerError }
            if yieldWhenAway, let plan = background, plan.handOver.isAway { return false }
            // SDK 4.0.5: a range kept beside the partial file is joined with or without a background plan (a range of
            // section 35 is kept so); the progress was told its bytes as they arrived, so only the rest is told now
            let keptRange = BackgroundRange.file(part: part, lower: have)
            if let joined = try join(part, at: have, size: f.size, hash: hash) {
                let metered = min(joined, download?.takeMetered(keptRange) ?? 0)
                // SDK 4.0.5 (38.8): a range this call's split did not fetch was brought by a background task, or left by
                // an earlier call or process: kept bytes, carried by the system
                if metered == 0 {
                    report.joinedBackground = true
                    report.keptBytes += joined
                }
                have += joined
                report.downloadedBytes += joined
                fetched?.withLock { $0 += joined }
                meter?.add(joined - metered)
                continue
            }
            if let plan = background, plan.policy == .whenResigning {
                if let first = theirs {
                    if plan.handOver.isActive {
                        await takeBack(plan, f, in: folder)
                        theirs = nil
                        continue
                    }
                    if have >= first {
                        let brought = try await awaitBackground(plan, part, at: have)
                        if !brought, plan.stopped() == nil, !plan.handOver.isActive {
                            // every task has ended and the next byte is not there: a failed attempt, and the
                            // range is handed over again (4.0.1: to the next host, 28.4)
                            streaming.resumeElsewhere(f.path)
                            try await afterFailedAttempt(.offline("the background transfer of \(f.path) ended without its next byte"), &retries)
                            await handResigned(plan, f, part: part, from: have, in: folder)
                        }
                        continue
                    }
                    // the app's own range is not finished: it goes on below, up to `first`
                } else if plan.handOver.isAway {
                    // away with nothing handed over for this file: everything from here is the background's
                    await handResigned(plan, f, part: part, from: have, in: folder)
                    theirs = have
                    continue
                }
            } else if let plan = background {
                let away = plan.handOver.isAway
                if plan.policy == .whenLeaving ? away : !handed {
                    handed = true
                    if away { report.handed = true }
                    await backgroundRound(plan, f, part: part, from: have, in: folder)
                    // the round brought the next byte, or the app is back and waits for the tasks or fetches the rest
                    // itself: go on
                    let brought = BackgroundRange.kept(beside: part).contains { $0.lower == have }
                    if !brought, plan.policy == .whenLeaving, plan.handOver.isAway {
                        streaming.resumeElsewhere(f.path)
                        try await afterFailedAttempt(.offline("the background transfer of \(f.path) ended without its next byte"), &retries)
                    }
                    continue
                }
            }
            // SDK 4.0.2 (SPEC 16.7): a task of this file still on its way (handed over before the app came back, or by an
            // earlier process, 4.0.1's ranges too) is completed, never fetched again: at its first byte the app waits for
            // it (`adopt`), and the app's request stops where the first of them begins
            var nextPending = f.size
            if let plan = background, theirs == nil {
                let mine = await plan.transport.pending(prefix: BackgroundRange.prefix(folder: plan.folder))
                    .compactMap { BackgroundRange(key: $0) }.filter { $0.path == f.path && $0.lower >= have }
                if let task = mine.first(where: { $0.lower == have }) {
                    try await adopt(plan, task, part: part)
                    continue
                }
                nextPending = mine.map(\.lower).min() ?? f.size
            }
            let before = have
            // not past the first byte of a range that is kept already or of a task on its way, nor past the first byte
            // that is the background's
            let nextKept = BackgroundRange.kept(beside: part).first(where: { $0.lower > before })?.lower ?? f.size
            let next = min(nextKept, nextPending, theirs ?? f.size)
            // SDK 4.0.2 (SPEC 16.7): the rest of the file in one request; it stops short only where a kept range begins
            let upper = next - 1
            if before == 0 { try? fm.removeItem(at: kept) }
            // unreadable is taken as not there here, for the same reason
            let validator = before > 0 ? (try? String(contentsOf: kept, encoding: .utf8)) : nil
            var failure: RecognizerError?
            // the server sent the whole file in place of the range: every byte on disk is then this request's
            let restarted = Locked(false)
            let path = f.path
            let size = f.size
            // SDK 4.0.5: the request's control. The split file's request to the end of the file is the decide's (35.6
            // `main`, `req`); another file's request of a split download tells its host's bytes (`lane`)
            let control = split != nil ? split?.fileRequest(lower: before, end: next) : download?.laneControl(lower: before, end: next)
            // told when the request has ended, and (for `whenResigning`) when the app's state changes
            let (events, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(8))
            let ended = Locked(false)
            let request = Task { () async -> RecognizerError? in
                defer {
                    ended.withLock { $0 = true }
                    signal.yield()
                }
                do throws(RecognizerError) {
                    _ = try await streaming.stream(path, lower: before, upper: upper, size: size, validator: validator, into: part, hash: hash,
                                                   control: control,
                                                   started: { (answered: String?, whole: Bool) in
                                                       // the answer that starts the partial file, or starts it again
                                                       guard before == 0 || whole else { return }
                                                       if whole, before > 0 { restarted.withLock { $0 = true } }
                                                       if let answered {
                                                           try? Data(answered.utf8).write(to: kept, options: .atomic)
                                                       } else {
                                                           try? FileManager.default.removeItem(at: kept)
                                                       }
                                                   },
                                                   received: { (n: Int64) in
                                                       meter?.add(n)
                                                       if n > 0 { firstByte?() }
                                                   })
                    return nil
                } catch {
                    return error
                }
            }
            if let plan = background, plan.policy == .whenResigning {
                // the request is not cut when the app resigns or enters the background: it goes on to the end of
                // its range, and meanwhile the state is followed
                let watch = plan.handOver.onChange { signal.yield() }
                signal.yield()
                for await _ in events {
                    if ended.withLock({ $0 }) { break }
                    if theirs == nil, !plan.handOver.isActive {
                        await handResigned(plan, f, part: part, from: upper + 1, in: folder)
                        theirs = upper + 1
                    } else if theirs != nil, plan.handOver.isActive {
                        await takeBack(plan, f, in: folder)
                        theirs = nil
                    }
                }
                plan.handOver.remove(watch)
                // the call was cancelled: the request ends with it
                if Task.isCancelled { request.cancel() }
                failure = await request.value
            } else {
                // the app leaves the foreground: the request ends where it stands
                // SDK 4.0.5: the ranges of section 35 end with it (they keep what they wrote, in their own files)
                var leaving: UUID?
                if let plan = background, plan.policy == .whenLeaving {
                    leaving = plan.handOver.onAway {
                        request.cancel()
                        split?.cancelAll()
                    }
                }
                failure = await withTaskCancellationHandler {
                    await request.value
                } onCancel: {
                    request.cancel()
                    split?.cancelAll()
                }
                if let leaving { background?.handOver.remove(leaving) }
            }
            // SDK 4.0.5 (35.6): the decide is told the request's end, and its ranges end before the loop goes on; a
            // refusal one of them got is the call's answer
            var resumeAsked = false
            if let split {
                let away = background?.policy == .whenLeaving && (background?.handOver.isAway ?? false)
                if let control { split.fileRequestEnded(control, failed: failure != nil, cancelled: Task.isCancelled || away) }
                await split.idle()
                if let refusal = split.refusal { throw refusal.recognizerError }
                resumeAsked = split.takeResume() != nil
            }
            // what is on disk now is what counts, however the request ended
            let onDisk = Self.sizeOnDisk(part)
            let added = restarted.withLock { $0 } ? onDisk : max(0, onDisk - before)
            report.downloadedBytes += added
            fetched?.withLock { $0 += added }
            report.fetchedBytes += added
            // SDK 4.0.5 (38.6): the file started over, the whole file in the partial file's place
            if restarted.withLock({ $0 }) { report.restarted[validator != nil ? "validator" : "other", default: 0] += 1 }
            have = onDisk
            if failure == nil {
                if onDisk > before || restarted.withLock({ $0 }) || control?.reached == true {
                    // SDK 4.0.5 (35.5 item 9): a remainder the decide asks to resume, with no range of it running, is 16.2's
                    // resume: its pause and its count, before the next request
                    if resumeAsked, !Task.isCancelled {
                        try await afterFailedAttempt(.offline("a range of \(f.path) on a second host ended before its end"), &retries)
                    }
                    continue
                }
                // an answer that brought no new byte is a failed attempt, whatever it said
                failure = .updateDeferred("the download server's answer brought no new byte of \(f.path)")
            }
            guard let failure else { continue }
            // SDK 4.0.5 (35.5 items 7 to 9): the decide gave what this request left to a range of another host (no
            // remainder to resume): that is no failed attempt of 16.2, no pause and no count
            if let split, control?.taken == true, !Task.isCancelled, split.alive, carried < 8, !resumeAsked {
                carried += 1
                continue
            }
            // ended because the app left, not by the network: the hand-over follows, and no try is counted
            if let plan = background, plan.policy == .whenLeaving, plan.handOver.isAway, !Task.isCancelled { continue }
            // `whenResigning`: the app's own range failed while the app is in the background, where the app cannot
            // go on with it: what is left of it goes to the background too
            if let plan = background, plan.policy == .whenResigning, plan.handOver.isAway, !Task.isCancelled, Self.isResumed(failure) {
                await handResigned(plan, f, part: part, from: have, in: folder)
                theirs = have
                continue
            }
            if case .serverRejected(status: 416, _, _, _) = failure {
                // the stored bytes run past the server's file: they go, with their validator, and the file starts
                // again as one of its tries
                report.restarted["too_long", default: 0] += 1
                try? fm.removeItem(at: part)
                try? fm.removeItem(at: kept)
                guard fm.createFile(atPath: part.path, contents: nil) else { throw .storageFailed("cannot create \(f.path).part") }
                hash.restart()
                meter?.add(-have)
                have = 0
                try await afterFailedAttempt(failure, &retries)
                continue
            }
            guard Self.isResumed(failure) else { throw failure }
            try await afterFailedAttempt(failure, &retries)
        }
        try? fm.removeItem(at: kept)
        try? fm.removeItem(at: HTTPClient.wholeFile(beside: part))
        // a kept range that was never needed (the foreground had its bytes first)
        for range in BackgroundRange.kept(beside: part) { try? fm.removeItem(at: range.file) }
        return true
    }

    static func defaultFreeSpace(_ url: URL) -> Int64 {
        var dir = url
        while !FileManager.default.fileExists(atPath: dir.path), dir.pathComponents.count > 1 { dir.deleteLastPathComponent() }
        let v = try? dir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        if let n = v?.volumeAvailableCapacityForImportantUsage, n > 0 { return n }
        return Int64(v?.volumeAvailableCapacity ?? Int.max)
    }

    /// Installs `profile` of `manifest` into `folder` (which may hold files of an earlier, interrupted install): the
    /// CPU set, then the profile's accelerator files when it has any (a failure there leaves the CPU set working and
    /// is reported in `appleUnavailable`). Writes the manifest there last.
    func install(_ manifest: ModelManifest, profile: DownloadProfile, into folder: URL) async throws(RecognizerError) -> InstallReport {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var report = InstallReport()
        let cpu = profile.cpuFiles(manifest)
        meter?.start(total: DownloadProfile.bytes(cpu))
        try checkSpace(cpu, in: folder)
        // SDK 4.0.5 (35.1): the CPU set's largest file may take a second host for its tail; the accelerator's files never.
        // Not with the measurement's background policies, which keep one file at a time and hand whole files over.
        var me = self
        if let split, background == nil || background?.policy == .whenLeaving { me.download = SplitDownload(plan: split, files: cpu) }
        try await me.ensureAll(cpu, in: folder, report: &report, counted: true)
        try manifest.write(to: folder)
        // SDK 4.0.5: the self-test set, the model's sample clips, right after the CPU set; best effort: a failure, the
        // network's included, leaves the model as it is (its sample clips are then the SDK's bundled ones)
        let samples = profile.sampleFiles(manifest).filter { s in !cpu.contains { $0.localPath == s.localPath } }
        var sampled: [ModelManifest.File] = []
        if !samples.isEmpty {
            do throws(RecognizerError) {
                try await ensureAll(samples, in: folder, report: &report, counted: false)
                sampled = samples
            } catch {}
        }
        if !profile.appleFiles(manifest).isEmpty {
            do throws(RecognizerError) {
                let a = try await installAccelerator(manifest, profile: profile, into: folder)
                report.merge(a)
            } catch {
                if case .offline = error { throw error }
                report.appleUnavailable = "\(error)"
            }
        }
        var kept = cpu + sampled
        for f in (report.appleUnavailable == nil ? profile.appleFiles(manifest) : []) where !kept.contains(where: { $0.localPath == f.localPath }) {
            kept.append(f)
        }
        report.profileBytes = DownloadProfile.bytes(kept)
        report.diskBytes = kept.reduce(0) { $0 + ($1.isEncrypted ? $1.deviceFormSize : $1.localSize) }
        return report
    }

    /// The accelerator files of `profile` (the Core ML package with its specification where the build ships it, the
    /// context's keep table, the self-test set), fetched as every file is: the encrypted ones as their CDN form,
    /// installed by the Core to this device's form (`install`). The Core opens the program itself
    /// (`qlc_accel_prepare`, 18.5.6); the SDK never reads it. The full program only: the Core reads no QLPD1 delta
    /// (the Core's hardening rules).
    func installAccelerator(_ manifest: ModelManifest, profile: DownloadProfile,
                            into folder: URL) async throws(RecognizerError) -> InstallReport {
        let files = profile.appleFiles(manifest)
        guard !files.isEmpty else { throw .neuralEngineUnavailable("the build lists no accelerator files for \(profile.context)") }
        guard install != nil || !files.contains(where: \.isEncrypted) else {
            throw .neuralEngineUnavailable("no Core to install the encrypted accelerator files")
        }
        var report = InstallReport()
        try checkSpace(files, in: folder)
        try await ensureAll(files, in: folder, report: &report, counted: false)
        report.profileBytes = DownloadProfile.bytes(files)
        report.diskBytes = files.reduce(0) { $0 + ($1.isEncrypted ? $1.deviceFormSize : $1.localSize) }
        return report
    }

    /// Whether a decoded plain file is on disk with the manifest's size and SHA-256.
    static func verified(_ f: ModelManifest.File, in folder: URL) -> Bool {
        guard !f.isEncrypted, present(f, in: folder), let (_, sha) = try? ModelManifest.digest(folder.appendingPathComponent(f.localPath)) else { return false }
        return sha == f.localSHA256
    }

    /// Room for `files` not on disk yet (stored and decoded bytes), with 64 MB to spare. SDK 4.1.0: an encrypted file
    /// whose whole CDN form is on disk already (an update's, kept for its installs: `holdInstalls`) needs room for its
    /// device form only.
    func checkSpace(_ files: [ModelManifest.File], in folder: URL) throws(RecognizerError) {
        let needed = files.filter { !Self.present($0, in: folder) }
        let want = needed.reduce(Int64(0)) { (n: Int64, f: ModelManifest.File) -> Int64 in
            let stored = f.isEncrypted && Self.sizeOnDisk(folder.appendingPathComponent(f.path)) == f.size ? 0 : f.size
            return n + stored + (f.isEncrypted ? f.deviceFormSize : f.localSize)
        }
        let free = freeSpace(folder)
        guard free >= want + (64 << 20) else { throw .insufficientStorage(needed: want + (64 << 20), available: free) }
    }

    /// Whether the file is on disk as the SDK keeps it, with its size: the decoded plain file, or the device form of
    /// an encrypted one (its records' tags are checked by the Core at every open).
    static func present(_ f: ModelManifest.File, in folder: URL) -> Bool {
        let url = folder.appendingPathComponent(f.isEncrypted ? f.localPath + ".qld" : f.localPath)
        let v = try? url.resourceValues(forKeys: [.fileSizeKey])
        return v?.fileSize.map(Int64.init) == (f.isEncrypted ? f.deviceFormSize : f.localSize)
    }

    /// The most files one install fetches at a time (4.0.1). The largest file starts first, so the big weights file
    /// is on its way at once and the small files fill the other places; they go to the same host, so the system runs
    /// them as streams of one HTTP/2 or HTTP/3 connection.
    static let parallelFiles = Locked(4)

    /// What `obtain` brought one file to.
    enum Obtained: Sendable {
        /// Nothing more to do: it was on disk already, or it is a plain file now in place and verified.
        case inPlace
        /// The CDN form of an encrypted file, whole and verified against the signed manifest: the Core's install is
        /// left. `downloads`: the times it was fetched in this call (0: an earlier call left it on disk).
        case cdnForm(URL, downloads: Int)
        /// The app left while it was on its way (`ensureAll`, policy `whenLeaving`): what is on disk stays, and the
        /// install that goes on one file at a time takes it up.
        case leftHalfway
    }

    /// Every file of `files` on disk, decoded and verified, the encrypted ones installed by the Core (`ensure` for
    /// each). 4.0.1: at most `parallelFiles` files are fetched at a time, the largest first; the Core's installs stay
    /// one at a time and in the order of `files` (the manifest's), each as soon as the files before it are in. The
    /// first failure ends the call with its own error; the other transfers are cancelled, and every byte they wrote
    /// stays in its partial file for the next call. When the app leaves during it (policy `whenLeaving`), the files
    /// stop where they stand and the rest goes on one file at a time, which hands it to the background session as
    /// before. The policies of the measurement on a phone (`whenResigning`, `fromFirstByte`) keep one file at a time.
    /// Before 4.0.1: one file at a time, each request after the last.
    func ensureAll(_ files: [ModelManifest.File], in folder: URL, report: inout InstallReport, counted: Bool) async throws(RecognizerError) {
        let width = min(Self.parallelFiles.withLock { $0 }, files.count)
        let meter = counted ? self.meter : nil
        var owed = Array(files.indices)
        // what the progress holds for a file already (a file the app's leaving stopped), counted once
        var floors: [Int: Int64] = [:]
        if width > 1, background == nil || background?.policy == .whenLeaving {
            (owed, floors) = try await fetchTogether(files, width: width, in: folder, report: &report, meter: meter)
        }
        for (k, i) in owed.enumerated() {
            // the files after this one go to the background with it, should the learner leave during it
            background?.later.withLock { $0 = owed[(k + 1)...].map { files[$0] } }
            let share = meter.map { Self.share(of: $0, size: files[i].size, floor: floors[i] ?? 0, counted: Locked(0)) }
            try await ensure(files[i], in: folder, report: &report, meter: floors[i] == nil ? meter : share)
        }
        background?.later.withLock { $0 = [] }
    }

    /// One file's part of an install's progress (`fetchTogether`): a count of the file's own bytes, as `ensure` makes
    /// it, that tells the install's meter what it adds above `floor` (bytes counted for the file already, before it
    /// went on one file at a time), so no byte is counted twice. `counted`: what the install's meter holds for it.
    static func share(of meter: ProgressMeter, size: Int64, floor: Int64, counted: Locked<Int64>) -> ProgressMeter {
        let last = Locked(floor)
        let own = ProgressMeter { (done: Int64, _: Int64) in
            let now = max(done, floor)
            let delta = last.withLock { (l: inout Int64) -> Int64 in
                defer { l = now }
                return now - l
            }
            counted.withLock { $0 = now }
            if delta != 0 { meter.add(delta) }
        }
        own.start(total: size)
        return own
    }

    /// One file of `fetchTogether`, as a task of its group: what `obtain` brought it to, with its own report.
    private func obtainTask(_ i: Int, _ f: ModelManifest.File, in folder: URL, meter: ProgressMeter?,
                            yieldWhenAway: Bool) async -> (Int, Result<(Obtained, InstallReport), RecognizerError>) {
        var r = InstallReport()
        do throws(RecognizerError) {
            // the files' ends are told by `fetchTogether`, which knows which failure was the call's
            let obtained = try await obtain(f, in: folder, report: &r, meter: meter, yieldWhenAway: yieldWhenAway, traced: false)
            return (i, .success((obtained, r)))
        } catch {
            return (i, .failure(error))
        }
    }

    /// The order `ensureAll` asks for the files in: the largest first, files of one size in the manifest's order.
    static func queue(_ files: [ModelManifest.File]) -> [Int] {
        files.indices.sorted { files[$0].size != files[$1].size ? files[$0].size > files[$1].size : $0 < $1 }
    }

    /// `ensureAll`'s files, at most `width` on their way at once. Returns the indices of the files left to install
    /// one at a time, in order (none unless the app left).
    private func fetchTogether(_ files: [ModelManifest.File], width: Int, in folder: URL, report: inout InstallReport,
                               meter: ProgressMeter?) async throws(RecognizerError) -> (owed: [Int], floors: [Int: Int64]) {
        let order = Self.queue(files)
        let yieldWhenAway = background != nil
        // each file counts its bytes in a share of the progress of its own
        let counted = files.indices.map { _ in Locked<Int64>(0) }
        let shares = files.indices.map { i in meter.map { Self.share(of: $0, size: files[i].size, floor: 0, counted: counted[i]) } }
        var ready: [Int: Obtained] = [:]
        var next = 0 // the next file of `files` the Core installs
        var failure: RecognizerError?
        var halfway = false
        await withTaskGroup(of: (Int, Result<(Obtained, InstallReport), RecognizerError>).self) { group in
            var launched = 0
            while launched < width {
                let i = order[launched], f = files[i]
                launched += 1
                group.addTask { await self.obtainTask(i, f, in: folder, meter: shares[i], yieldWhenAway: yieldWhenAway) }
            }
            for await (i, result) in group {
                switch result {
                case .failure(let error):
                    // the first failure is the call's; the transfers still on their way stop and keep what they wrote.
                    // SDK 4.0.5 (34.9.7): the call's failure ends its file; the files a sibling's failure stopped are
                    // in no outcome; a cancelled call ends every file in flight as cancelled
                    if failure == nil {
                        failure = error
                        group.cancelAll()
                        traceEnd(files[i], error)
                    } else if Task.isCancelled {
                        traceEnd(files[i], error)
                    }
                case .success(let (obtained, r)):
                    report.merge(r)
                    if case .leftHalfway = obtained { halfway = true } else {
                        ready[i] = obtained
                        traceEnd(files[i], nil)
                    }
                }
                // the Core's installs, in order, as far as the files are here
                while failure == nil, !halfway, let obtained = ready.removeValue(forKey: next) {
                    if case .cdnForm(let cdn, let n) = obtained {
                        do throws(RecognizerError) {
                            try await coreInstall(files[next], cdn: cdn, downloads: n, in: folder, report: &report, meter: shares[next])
                        } catch {
                            failure = error
                            group.cancelAll()
                            break
                        }
                    }
                    next += 1
                }
                if failure == nil, !halfway, launched < order.count {
                    let j = order[launched], f = files[j]
                    launched += 1
                    group.addTask { await self.obtainTask(j, f, in: folder, meter: shares[j], yieldWhenAway: yieldWhenAway) }
                }
            }
        }
        if let failure { throw failure }
        // the files the Core has not installed: those the app's leaving stopped, and (after a leaving) any after them,
        // each with what the progress holds for it
        let owed = Array(next..<files.count)
        return (owed, Dictionary(uniqueKeysWithValues: owed.map { ($0, counted[$0].withLock { $0 }) }))
    }

    /// One file on disk, decoded and verified: kept if already there and matching, else downloaded (resuming a
    /// `.part`), checked, inflated, checked. One retry after a mismatch.
    func ensure(_ f: ModelManifest.File, in folder: URL, report: inout InstallReport, counted: Bool = false) async throws(RecognizerError) {
        try await ensure(f, in: folder, report: &report, meter: counted ? meter : nil)
    }

    private func ensure(_ f: ModelManifest.File, in folder: URL, report: inout InstallReport, meter: ProgressMeter?) async throws(RecognizerError) {
        if case .cdnForm(let cdn, let n) = try await obtain(f, in: folder, report: &report, meter: meter, yieldWhenAway: false) {
            try await coreInstall(f, cdn: cdn, downloads: n, in: folder, report: &report, meter: meter)
        }
    }

    /// `ensure` up to the Core's install: the file kept when it is on disk and matching, a CDN form an earlier call left
    /// handed on, else the file downloaded (`download`).
    /// SDK 4.0.5 (STEERING_40 34.9.7): a file's download ended, with its failure or none (counted on its hosts).
    private func traceEnd(_ f: ModelManifest.File, _ error: RecognizerError?) {
        guard let cdn = source as? CDNFileSource else { return }
        guard let error else { return cdn.fileEnded(f.path, .done) }
        cdn.fileEnded(f.path, DownloadTrace.end(of: error, cancelled: Task.isCancelled))
    }

    /// `traced`: tells the file's end (34.9.7); `fetchTogether` tells it itself.
    private func obtain(_ f: ModelManifest.File, in folder: URL, report: inout InstallReport, meter: ProgressMeter?,
                        yieldWhenAway: Bool, traced: Bool = true) async throws(RecognizerError) -> Obtained {
        guard traced else { return try await obtainOnce(f, in: folder, report: &report, meter: meter, yieldWhenAway: yieldWhenAway) }
        do throws(RecognizerError) {
            let o = try await obtainOnce(f, in: folder, report: &report, meter: meter, yieldWhenAway: yieldWhenAway)
            if case .leftHalfway = o {} else { traceEnd(f, nil) }
            return o
        } catch {
            traceEnd(f, error)
            throw error
        }
    }

    private func obtainOnce(_ f: ModelManifest.File, in folder: URL, report: inout InstallReport, meter: ProgressMeter?,
                            yieldWhenAway: Bool) async throws(RecognizerError) -> Obtained {
        let dst = folder.appendingPathComponent(f.localPath)
        if f.isEncrypted {
            if Self.present(f, in: folder) {
                meter?.add(f.size)
                return .inPlace
            }
            // a CDN form a stopped install left (no lease then): installed now, without a download
            let cdn = folder.appendingPathComponent(f.path)
            if let (size, sha) = try? ModelManifest.digest(cdn), size == f.size, sha == f.sha256 { return .cdnForm(cdn, downloads: 0) }
        } else if Self.present(f, in: folder), let (_, sha) = try? ModelManifest.digest(dst), sha == f.localSHA256 {
            meter?.add(f.size)
            return .inPlace
        }
        if !f.isEncrypted { try? FileManager.default.removeItem(at: dst) }
        return try await download(f, in: folder, after: 0, report: &report, meter: meter, yieldWhenAway: yieldWhenAway)
    }

    /// The file downloaded and checked (`fetch`), at most two times in a call in all: `after` is how many times it was
    /// fetched in this call already. A mismatch starts it again while a try is left.
    private func download(_ f: ModelManifest.File, in folder: URL, after done: Int, report: inout InstallReport, meter: ProgressMeter?,
                          yieldWhenAway: Bool) async throws(RecognizerError) -> Obtained {
        var downloads = done
        while true {
            downloads += 1
            let before = report.downloadedBytes
            var kept: Int64 = 0
            do throws(RecognizerError) {
                switch try await fetch(f, in: folder, report: &report, meter: meter, kept: &kept, yieldWhenAway: yieldWhenAway) {
                case .placed: return .inPlace
                case .halfway: return .leftHalfway
                case .cdnForm(let cdn): return .cdnForm(cdn, downloads: downloads)
                }
            } catch {
                guard case .checksumMismatch = error, downloads < 2 else { throw error }
                // the file starts again: what was counted for it goes back
                meter?.add(-(kept + report.downloadedBytes - before))
            }
        }
    }

    /// The Core's install of a verified CDN form. A container the Core refuses as damaged is downloaded once more
    /// (a CDN form an earlier call left does not count as a download of this call): `ensure`'s rule, the same with
    /// one file at a time or several.
    private func coreInstall(_ f: ModelManifest.File, cdn: URL, downloads: Int, in folder: URL, report: inout InstallReport,
                             meter: ProgressMeter?) async throws(RecognizerError) {
        // SDK 4.1.0: an update's files wait on disk for their installs in one window (`holdInstalls`)
        if holdInstalls {
            if downloads == 0 { meter?.add(f.size) }
            return
        }
        // SDK 4.0.5 (38.5 item 2): a lease asked beside the transfer is answered before the Core installs a file
        if let beforeInstall { try await beforeInstall.run() }
        var cdn = cdn, downloads = downloads
        while true {
            do throws(RecognizerError) {
                try installEncrypted(f, cdn: cdn)
                if downloads == 0 { meter?.add(f.size) }
                return
            } catch {
                guard case .checksumMismatch = error, downloads < 2, redownloadRefused else { throw error }
                // the file starts again: what was counted for it goes back
                if downloads > 0 { meter?.add(-f.size) }
            }
            guard case .cdnForm(let again, let n) = try await download(f, in: folder, after: downloads, report: &report, meter: meter,
                                                                      yieldWhenAway: false) else { return }
            cdn = again
            downloads = n
        }
    }

    /// What one `fetch` did.
    private enum Fetched {
        /// A plain file, in place and verified.
        case placed
        /// An encrypted file's CDN form, whole and verified, at this URL.
        case cdnForm(URL)
        /// The app left before the file was whole (`yieldWhenAway`).
        case halfway
    }

    private func fetch(_ f: ModelManifest.File, in folder: URL, report: inout InstallReport, meter: ProgressMeter?,
                       kept: inout Int64, yieldWhenAway: Bool) async throws(RecognizerError) -> Fetched {
        let fm = FileManager.default
        let part = folder.appendingPathComponent(f.path + ".part")
        let dst = folder.appendingPathComponent(f.localPath)
        try? fm.createDirectory(at: part.deletingLastPathComponent(), withIntermediateDirectories: true)
        // SDK 4.0.5 (38.6): a whole file an earlier process left on its way beside the partial file takes its place
        if Self.takeBeside(part) { report.restarted["validator", default: 0] += 1 }
        // the size on disk now: a URL's cached resource value made a resumed download start at 0 (3.1.5)
        var have = fm.fileExists(atPath: part.path) ? Self.sizeOnDisk(part) : -1
        if have > f.size {
            try? fm.removeItem(at: part)
            try? fm.removeItem(at: Self.validatorFile(part))
            have = -1
            report.restarted["too_long", default: 0] += 1
        }
        if have < 0 {
            guard fm.createFile(atPath: part.path, contents: nil) else { throw .storageFailed("cannot create \(f.path).part") }
            have = 0
        } else if have > 0 {
            // SDK 4.0.5 (38.8): `resumed` and the kept bytes are what an earlier call or process left
            let left = keptAtStart.map { min(have, $0[f.path] ?? 0) } ?? have
            if left > 0 {
                report.resumed = true
                report.keptBytes += left
            }
            kept = have
            meter?.add(have)
        }
        // 4.0.1: the SHA-256 as the bytes are written (the bytes kept from an earlier call hashed first), so the file
        // is not read again once its last byte is in. Before 4.0.1 it was read whole after the last byte.
        let hash = PartHasher.resuming(part, have: have)
        // SDK 4.0.5 (section 35): the split file of the CPU set's download has its session while it is fetched
        let session = download?.session(for: f, part: part, source: source, meter: meter)
        defer { session?.finish() }
        if let streaming = source as? any StreamingModelFileSource {
            guard try await stream(streaming, f, part: part, from: have, hash: hash, yieldWhenAway: yieldWhenAway, split: session,
                                   report: &report, meter: meter) else { return .halfway }
            have = f.size
        }
        guard let h = try? FileHandle(forWritingTo: part) else { throw .storageFailed("cannot open \(f.path).part") }
        do {
            try h.seek(toOffset: UInt64(have))
            while have < f.size {
                // the rest of the file in one request (SPEC 16.7)
                let upper = f.size - 1
                let piece = try await source.bytes(f.path, lower: have, upper: upper, size: f.size)
                guard Int64(piece.count) == upper - have + 1 else { throw RecognizerError.offline("short range for \(f.path)") }
                try h.write(contentsOf: piece)
                hash.append(piece, at: have)
                have += Int64(piece.count)
                report.downloadedBytes += Int64(piece.count)
                fetched?.withLock { $0 += Int64(piece.count) }
                meter?.add(Int64(piece.count))
            }
            try h.synchronize()
            try h.close()
        } catch let e as RecognizerError {
            try? h.close()
            throw e
        } catch {
            try? h.close()
            throw .storageFailed("cannot write \(f.path).part: \(error.localizedDescription)")
        }
        var (size, sha) = try hash.digest(of: part)
        // SDK 4.0.5 (35.7 item 3): in the share, the check goes to the decide. A mismatch with two hosts fetches every
        // range the others brought again from the host that brought the most, written over them, and the file is checked
        // again; a second mismatch, or one host only, starts the file again from 0 without the hosts found bad. The
        // refetch is not one of the file's two downloads (16.1) and the progress does not move for it.
        if let session, session.verifies {
            var ok = size == f.size && sha == f.sha256
            check: while true {
                switch await session.hashed(ok) {
                case .passed:
                    break check
                case .refetched:
                    (size, sha) = try ModelManifest.digest(part)
                    ok = size == f.size && sha == f.sha256
                case .restart:
                    Self.removeWorkingFiles(of: part)
                    (source as? CDNFileSource)?.hosts?.restart(f.path, avoiding: session.badHosts)
                    throw .checksumMismatch(file: f.path)
                }
            }
        }
        guard size == f.size, sha == f.sha256 else {
            if let h = (source as? CDNFileSource)?.lastHost(f.path) { badBody?(h) }
            try? fm.removeItem(at: part)
            report.restarted["hash", default: 0] += 1
            throw .checksumMismatch(file: f.path)
        }
        if f.isEncrypted {
            // the CDN form, verified against the signed manifest: the Core installs it (no plaintext is written)
            let cdn = folder.appendingPathComponent(f.path)
            try? fm.removeItem(at: cdn)
            do { try fm.moveItem(at: part, to: cdn) } catch {
                try? fm.removeItem(at: part)
                throw .storageFailed("cannot place \(f.path): \(error.localizedDescription)")
            }
            return .cdnForm(cdn)
        } else if f.isGzip {
            let out: Gzip.Output
            do throws(RecognizerError) { out = try Gzip.inflate(part, to: dst) } catch {
                try? fm.removeItem(at: part)
                try? fm.removeItem(at: dst)
                throw error
            }
            try? fm.removeItem(at: part)
            guard out.size == f.localSize, out.sha256 == f.localSHA256 else {
                try? fm.removeItem(at: dst)
                throw .checksumMismatch(file: f.localPath)
            }
        } else {
            try? fm.removeItem(at: dst)
            do { try fm.moveItem(at: part, to: dst) } catch {
                try? fm.removeItem(at: part)
                throw .storageFailed("cannot place \(f.localPath): \(error.localizedDescription)")
            }
        }
        return .placed
    }
}

/// SDK 4.0.5: what an install awaits before the Core installs a file (`ModelInstaller.beforeInstall`; a struct for the
/// reason `EncryptedInstall` is one).
struct InstallGate: Sendable {
    let run: @Sendable () async throws(RecognizerError) -> Void
}

/// The Core's install of one encrypted file (a struct, so the typed-throws function is never a generic argument: that
/// needs iOS 18 at run time).
struct EncryptedInstall: Sendable {
    let run: @Sendable (ModelManifest.File) throws(RecognizerError) -> Void
}

extension ModelInstaller {
    /// The Core installs a verified CDN form: on success the CDN form goes (the device form is what loads); when the
    /// Core refuses the container it goes too, and the caller downloads it once more; when there is no lease yet it
    /// stays, and the next install uses it without a download.
    func installEncrypted(_ f: ModelManifest.File, cdn: URL) throws(RecognizerError) {
        guard let install else { throw .modelIncompatible("an encrypted file and no Core to install it") }
        do throws(RecognizerError) {
            try install.run(f)
        } catch {
            if case .checksumMismatch = error { try? FileManager.default.removeItem(at: cdn) }
            throw error
        }
        try? FileManager.default.removeItem(at: cdn)
    }
}

/// Stored files from a local folder (a staged copy of the server folder): for tests and offline installs.
struct DirectoryFileSource: ModelFileSource {
    let root: URL
    init(root: URL) { self.root = root }
    func bytes(_ path: String, lower: Int64, upper: Int64, size: Int64) async throws(RecognizerError) -> Data {
        guard let h = try? FileHandle(forReadingFrom: root.appendingPathComponent(path)) else { throw .modelMissing(path) }
        defer { try? h.close() }
        do {
            try h.seek(toOffset: UInt64(lower))
            return try h.read(upToCount: Int(upper - lower + 1)) ?? Data()
        } catch {
            throw .modelMissing(path)
        }
    }
}
