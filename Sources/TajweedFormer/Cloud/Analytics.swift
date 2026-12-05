import Foundation

/// Why a session or recognizer is not on the Neural Engine, as the server counts them.
enum FallbackReason: String, Sendable, CaseIterable, Codable {
    /// A head came out NaN or infinite.
    case nonFinite = "non_finite"
    /// A chunk took more than three times its audio.
    case deadline
    /// The OS cannot run the package (older than iOS 18 / macOS 15), or the device has no Neural Engine.
    case aneUnavailable = "ane_unavailable"
    case npuUnavailable = "npu_unavailable"
    /// The package did not load, or failed its self-test.
    case modelLoad = "model_load"
    case thermal
    case memory
    case other
}

/// Histogram bucket names and upper bounds (the last bucket takes everything above).
enum Histogram {
    static let latency = (["le_5", "le_10", "le_20", "le_40", "le_80", "le_160", "le_320", "gt_320"], [5.0, 10, 20, 40, 80, 160, 320])
    static let rtf = (["le_0_1", "le_0_25", "le_0_5", "le_1", "gt_1"], [0.1, 0.25, 0.5, 1])
    static let startup = (["le_250", "le_500", "le_1000", "le_2000", "le_4000", "gt_4000"], [250.0, 500, 1000, 2000, 4000])
    static let margin = (["le_0_5", "le_1", "le_2", "le_4", "le_8", "gt_8"], [0.5, 1, 2, 4, 8])
    static let confidence = (["le_0_5", "le_0_7", "le_0_8", "le_0_9", "le_0_95", "gt_0_95"], [0.5, 0.7, 0.8, 0.9, 0.95])
    static let compileMs = (["le_1000", "le_5000", "le_15000", "le_30000", "le_60000", "le_120000", "gt_120000"],
                            [1000.0, 5000, 15000, 30000, 60000, 120000])
    static let stallMs = (["le_50", "le_100", "le_200", "le_300", "le_500", "le_1000", "gt_1000"], [50.0, 100, 200, 300, 500, 1000])
    /// Speedup (CPU median / accelerator median): below 0.5, below 1, then up to 1.5, 2, 3, 5, above 5.
    static let speedupNames = ["lt_0_5", "lt_1", "le_1_5", "le_2", "le_3", "le_5", "gt_5"]
    static func speedupIndex(_ v: Double) -> Int {
        if v < 0.5 { return 0 }
        if v < 1 { return 1 }
        return 2 + (index(v, [1.5, 2, 3, 5]))
    }

    static func index(_ v: Double, _ bounds: [Double]) -> Int { bounds.firstIndex { v <= $0 } ?? bounds.count }
}

/// What a cohort is (SDK 3.0.0): one per model version and build, context and backend of a day.
struct TelemetryCohort: Sendable, Hashable, Codable {
    /// The model version, `4.0.0`.
    var revision: String
    /// The build id (40 hex); empty when it is not known.
    var build: String
    var context: String
    /// `cpu`, `ane` (what actually ran).
    var backend: String

    init(revision: String, build: String = "", context: String, backend: String) {
        self.revision = revision
        self.build = build
        self.context = context
        self.backend = backend
    }

    /// Counts saved by SDK 2.x have no build.
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        revision = try c.decode(String.self, forKey: .revision)
        build = try c.decodeIfPresent(String.self, forKey: .build) ?? ""
        context = try c.decode(String.self, forKey: .context)
        backend = try c.decode(String.self, forKey: .backend)
    }

    var key: String { [revision, build, context, backend].joined(separator: "|") }
}

/// One take that ended, as telemetry counts it: no audio, no text, no ids, no times finer than the day. Everything
/// in it is measured by the SDK from the model's own outputs.
struct SessionTelemetry: Sendable, Hashable {
    var cohort: TelemetryCohort
    var audioSeconds: Double
    /// Processing time per chunk, and each chunk's audio length (for the real-time factor).
    var chunkSeconds: [Double]
    var chunkAudioSeconds: Double
    var throttled = false
    var thermalTransitions = 0
    /// Milliseconds from the recognizer's creation to its first chunk, for the first session of a launch.
    var coldStartMs: Double?
    /// The take ended with its Heads (`finish()`, or an end by itself that is not an error). A take that was cancelled
    /// or failed counts as a session and as aborted, and adds nothing to the fields below. A take that ended before
    /// any audio was pushed or captured is not recorded at all (SDK 3.1.1).
    var counts = true
    /// The take's input audio, floor(1000 * samples / rate) ms.
    var audioMs = 0
    /// The take's speech and silence frames of 40 ms: its active and inactive frames (`SpeechTracker.active`).
    var speechFrames = 0
    var silenceFrames = 0
    /// The greedy tokens of each selected CTC head over the take.
    var tokens: [String: Int] = [:]
    /// The compute time of the take's chunks, whole microseconds.
    var computeMicroseconds = 0
    /// The decoded layer's tokens: each one's margin and confidence (histograms only).
    var margins: [Double] = []
    var confidences: [Double] = []
    /// SDK 4.0 (17.8 `hour_speech_s`): the take's speech in milliseconds by the learner's local hour at each chunk.
    var hourSpeechMs: [Int: Int] = [:]

    /// What a take that counts adds to the SDK-measured counters: its input audio, its speech and silence frames (the
    /// active and inactive frames of `SpeechTracker`, from `log_probs` and `timing_log_probs`, which every Session
    /// computes whatever the app selected), the greedy tokens of each selected CTC head, its compute time. `ids` gives
    /// a head's greedy id per frame.
    mutating func count(audioMs: Int, selected: [String], computeMicroseconds: Int, ids: (String) -> [Int]) {
        counts = true
        self.audioMs = audioMs
        let top = ids(HeadID.logProbs.rawValue)
        speechFrames = SpeechTracker.speechFrames(SpeechTracker.active(logProbs: top, timing: ids(HeadID.timingLogProbs.rawValue)))
        silenceFrames = top.count - speechFrames
        for h in selected {
            let n = SpeechTracker.tokens(h == HeadID.logProbs.rawValue ? top : ids(h))
            if n > 0 { tokens[h] = n }
        }
        self.computeMicroseconds = computeMicroseconds
    }
}

/// Every event the SDK counts. A host can receive them too (`QuranLab.Options.analyticsSink`).
enum AnalyticsEvent: Sendable, Hashable {
    case modelLoaded(revision: String, milliseconds: Double, cohort: TelemetryCohort)
    case selfTest(passed: Bool, cohort: TelemetryCohort)
    /// A recognizer left (or never reached) the Neural Engine.
    case fallback(FallbackReason, cohort: TelemetryCohort)
    case sessionFinished(SessionTelemetry)
    case sessionAborted(cohort: TelemetryCohort)
    /// A model download: `revision` is the model version when it is known (else the build), `build` the build id.
    /// `failure`: why a download that failed failed (the telemetry's `failure_reasons`; Apple 3.1.5 and 4.0).
    case download(revision: String, build: String, profile: String, bytes: Int64, success: Bool, resumed: Bool,
                  failure: DownloadFailure? = nil, continuity: DownloadContinuity? = nil)
    /// The Neural Engine's promotion pipeline and in-session failovers (telemetry `promotions`).
    case promotion(PromotionTelemetry)
    /// SDK 4.0.2 (STEERING_40 34.6): one model request to a `models` host, for the per-host download counts.
    case modelHost(ModelHostSample)
    /// SDK 4.0.5 (SPLIT_40 35.9): one of the split decide's counts on a host (`probes`, `would_probe`, `gain` with its
    /// bucket as `n`, `slow_switches`, `bad_body`).
    case modelSplit(host: String, field: String, n: Int)
    /// SDK 4.0.5 (35.9 `wasted`): bytes a host sent that a cut discarded.
    case modelWasted(host: String, bytes: Int64)
    /// SDK 4.0.5 (35.9 `arms`): a CPU-set download ended (or failed) with `host` as P, inside the share (`acted`) or not.
    case modelArm(host: String, acted: Bool, failed: Bool)
    /// SDK 4.0.5 (API_40 37.3): an API request that ended, and a request of `route` that moved from `host` to `to`.
    case apiCall(ApiSample)
    case apiMove(host: String, route: String, to: String, why: String)
    /// SDK 4.0.5 (37.5): the first ask of the process for a model, ready or not.
    case ready(ReadySample)
    /// SDK 4.0.5 (STEERING_40 34.9.7): a model request moved from `host` to `to` for `why`; a file or a download ended on
    /// `host` (`moved`, `failed` with its class, `cancelled`, `paused`, `ready`, `not_ready`).
    case modelMove(host: String, to: String, why: String)
    case modelOutcome(host: String, field: String, cls: String?)
}

/// Receives every analytics event besides the SDK's own daily aggregates. Called on the recognition path: return
/// at once.
protocol AnalyticsSink: Sendable {
    func record(_ event: AnalyticsEvent)
}

/// Why a model download failed, as the telemetry's `downloads[].failure_reasons` names it (the server's
/// DOWNLOAD_FAILURES; Apple 3.1.5 and 4.0). Before, a failure carried no reason, and a download the network stopped or
/// that had no room was not counted at all.
/// SDK 4.0.5: what a download continued from, counted with it (so a delta never holds kept bytes
/// without the break they came from, or a start's time without its start).
struct DownloadContinuity: Sendable, Hashable {
    /// kB (1000 bytes) of kept bytes from an earlier process or call that the download used and did not fetch again.
    var resumedKB = 0
    /// The bucket of `resume_ms` (0 to 8): the time from the Client's creation to the first byte of the first resumed
    /// request, once per process that resumed at its start, in the download that request belongs to.
    var resumeBucket: Int?
    /// How the download went on after a break: `system`, `start` or `call` (the first of them that applies); nil: it
    /// went on from nothing an earlier call or process left.
    var continued: String?
    /// It was handed to the system when the app left (iOS tasks).
    var handed = false
    /// Files that started over, by the reasons of 38.6.
    var restarted: [String: Int] = [:]

    var isEmpty: Bool { resumedKB == 0 && resumeBucket == nil && continued == nil && !handed && restarted.isEmpty }

    /// From an install's report: `fromStart` when the Client's start resumed the download (38.5).
    init(_ r: InstallReport, fromStart: Bool = false, resumeBucket: Int? = nil) {
        resumedKB = Int(max(0, r.keptBytes) / 1000)
        // `system`: the system's carrier finished it while the app was away (no byte of the app's own after it)
        if r.joinedBackground && r.fetchedBytes == 0 { continued = "system" } else if r.keptBytes > 0 { continued = fromStart ? "start" : "call" }
        self.resumeBucket = continued == "start" ? resumeBucket : nil
        handed = r.handed
        restarted = r.restarted.filter { ContinuityRules.restartWhy.contains($0.key) && $0.value > 0 }
    }

    init() {}
}

enum DownloadFailure: String, Sendable, CaseIterable {
    case network, http
    case hashMismatch = "hash_mismatch"
    case signature, storage, other

    /// The name of a failure whose reason is `reason`: contract 24.8 (`ErrorRules.telemetryReason`).
    /// Before 24.8 a 5xx or a redirect, worded as no answer, was counted as `network`, and a manifest that did not
    /// parse as `signature`.
    init(reason: String) {
        self = DownloadFailure(rawValue: ErrorRules.telemetryReason(reason)) ?? .other
    }

    init(_ e: RecognizerError) {
        self.init(reason: ErrorCause.of(e, stage: "download").reason)
    }
}

/// On-device telemetry v2 as SDK 3.0.0 sends it: sums and histograms per UTC day and cohort, the downloads, the
/// promotions, and the counters the app reports itself (`reportRecited`, `reportChecks`). Recording is a lock and a
/// few additions into the day's open counts (saved on a utility queue). At each send point (`flush`) the open counts
/// of each day are sealed into a delta: the v2 body of what was counted since that day's previous delta, with a fresh
/// random `report_id`, saved before it is sent. A retry sends the same bytes with the same id (the server counts it
/// once). Counts go to the UTC day they happened in, so a delta never spans midnight; unsent deltas are kept 7 days
/// and sent oldest first.
///
/// The body is a closed schema on the server: an unknown field refuses the whole delta. `payload` is the one function
/// that writes it, and it builds `reported` from the fields it wrote.
/// Tried and rejected: one payload per completed day (2.0.0: a day's sessions reached the portal a day late);
/// re-sending the whole day so far at each send point (the server would count every send).
final class AnalyticsStore: Sendable {
    /// SDK 4.0.2 (STEERING_40 34.6): whether the daily telemetry carries `hosts`. On: the server accepts `hosts` on
    /// `POST /v1/events` (anything but 34.6's entries is a 400). Off, the counts are
    /// still measured and kept with the day, and left out of its delta; turning it off is this one line.
    static let sendsHostCounts = Locked(true)
    /// SDK 4.0.5 (API_40 37.6 item 1): whether the daily telemetry carries `api` and `ready`. ON: the server
    /// accepts them on `POST /v1/events` (the body is a closed schema, so a server
    /// without them answers 400 and the delta is dropped). Off, they are still counted and kept with the day, and left
    /// out of its delta when it is sealed; turning it off is this one line.
    static let sendsApiCounts = Locked(true)
    /// SDK 4.0.5 (STEERING_40 34.9.7): whether `hosts` entries carry `moves` and `outcome`. ON: the server
    /// accepts them. Off, they are counted and left out of the entries.
    static let sendsDownloadMoves = Locked(true)
    /// SDK 4.0.5 (SPLIT_40 35.9): whether `hosts` entries carry section 35's five fields (`probes`, `would_probe`,
    /// `gain`, `wasted`, `arms`). OFF until the server is confirmed to accept them (an entry
    /// with a key the server does not know is a 400 and the delta is dropped). Off, they are
    /// counted and left out of the entries.
    static let sendsSplitFields = Locked(false)
    /// SDK 4.0.5 (CONTINUITY_40 38.8, 38.9): whether `downloads` entries carry `resumed_kb`, `resume_ms`, `continued`,
    /// `handed` and `restarted`. ON: the server accepts them (the schemas
    /// are closed, so a server without them answers 400 and the delta is dropped). Off, they are still counted with the
    /// day's entries and left out of what is sent; turning it off is this one line.
    static let sendsContinuity = Locked(true)

    struct Cohort: Codable, Equatable {
        var cohort: TelemetryCohort
        var sessions = 0, minutes = 0.0, chunks = 0, aborted = 0
        var fallbacks: [String: Int] = [:]
        var selfTestPass = 0, selfTestFail = 0
        var latency = [Int](repeating: 0, count: 8)
        var rtf = [Int](repeating: 0, count: 5)
        var coldStart = [Int](repeating: 0, count: 6)
        var modelLoad = [Int](repeating: 0, count: 6)
        var thermalTransitions = 0, throttledSessions = 0
        var margin = [Int](repeating: 0, count: 6)
        var confidence = [Int](repeating: 0, count: 6)
        // SDK 3.0.0 (optional so days saved by 2.x decode)
        var takes: Int?
        var audioMs: Int?
        var speechMs: Int?
        var silenceMs: Int?
        var tokens: [String: Int]?
        var computeMicroseconds: Int?

        init(_ c: TelemetryCohort) { cohort = c }

        mutating func merge(_ o: Cohort) {
            sessions += o.sessions; minutes += o.minutes; chunks += o.chunks; aborted += o.aborted
            for (k, v) in o.fallbacks { fallbacks[k, default: 0] += v }
            selfTestPass += o.selfTestPass; selfTestFail += o.selfTestFail
            for i in latency.indices { latency[i] += o.latency[i] }
            for i in rtf.indices { rtf[i] += o.rtf[i] }
            for i in coldStart.indices { coldStart[i] += o.coldStart[i] }
            for i in modelLoad.indices { modelLoad[i] += o.modelLoad[i] }
            thermalTransitions += o.thermalTransitions; throttledSessions += o.throttledSessions
            for i in margin.indices { margin[i] += o.margin[i] }
            for i in confidence.indices { confidence[i] += o.confidence[i] }
            takes = (takes ?? 0) + (o.takes ?? 0)
            audioMs = (audioMs ?? 0) + (o.audioMs ?? 0)
            speechMs = (speechMs ?? 0) + (o.speechMs ?? 0)
            silenceMs = (silenceMs ?? 0) + (o.silenceMs ?? 0)
            computeMicroseconds = (computeMicroseconds ?? 0) + (o.computeMicroseconds ?? 0)
            var t = tokens ?? [:]
            for (k, v) in o.tokens ?? [:] { t[k, default: 0] += v }
            tokens = t
        }
    }

    struct Download: Codable, Equatable {
        var bytes: Int64 = 0, success = 0, failed = 0, resumed = 0
        /// Optional, so an earlier day's record decodes: the failed downloads by reason (`DownloadFailure`).
        var failureReasons: [String: Int]?
        /// SDK 4.0.5, optional so a day saved by 4.0.4 decodes: `resumed_kb`, `resume_ms` (9 counts),
        /// `continued`, `handed`, `restarted`.
        var resumedKB: Int?
        var resumeMs: [Int]?
        var continued: [String: Int]?
        var handed: Int?
        var restarted: [String: Int]?

        mutating func add(_ c: DownloadContinuity) {
            if c.resumedKB > 0 { resumedKB = (resumedKB ?? 0) + c.resumedKB }
            if let b = c.resumeBucket, (0...ContinuityRules.resumeMsBounds.count).contains(b) {
                var m = resumeMs ?? [Int](repeating: 0, count: ContinuityRules.resumeMsBounds.count + 1)
                m[b] += 1
                resumeMs = m
            }
            if let k = c.continued, ContinuityRules.continued.contains(k) { continued = (continued ?? [:]).merging([k: 1], uniquingKeysWith: +) }
            if c.handed { handed = (handed ?? 0) + 1 }
            if !c.restarted.isEmpty { restarted = (restarted ?? [:]).merging(c.restarted, uniquingKeysWith: +) }
        }
    }

    /// One `promotions` entry: a backend, model version, build and context.
    struct Promotion: Codable, Equatable {
        var backend: String
        var revision: String
        var context: String
        var attempts = 0, promoted = 0
        var failedAt: [String: Int] = [:]
        var reasons: [String: Int] = [:]
        var compileMs = [Int](repeating: 0, count: 7)
        var speedup = [Int](repeating: 0, count: 7)
        var failovers = 0
        var failoverCauses: [String: Int] = [:]
        var failoverStall = [Int](repeating: 0, count: 7)
        /// Promoted builds taken back to the CPU after an in-session failure.
        var demoted = 0
        /// Blank suspicions the CPU engine confirmed as correct (2.0.2; optional so days saved by 2.0.1 decode).
        var blankConfirmedOK: Int?
        /// The build id next to the version in `revision` (SDK 3.0.0; optional so days saved by 2.x decode).
        var build: String?
        /// SDK 4.0: attempts that passed the golden test and stayed on the CPU engine, the accelerator slower: each one's
        /// median chunk ms, accelerator and CPU (`slower_than_cpu`, at most 8 a day).
        var slowerThanCPU: [[Double]]?
        /// SDK 4.0.5: the live promotions of the key that day, each take's tally added when it ended
        /// (optional so days saved by 4.0.4 decode).
        var live: LiveDay?
        /// SDK 4.0.5: stages that prepare the program and ended because the device locked or the app left the foreground,
        /// by why (`locked`, `background`): never a failure (optional so days saved by 4.0.4 decode).
        var notNow: [String: Int]?

        var activity: Int {
            attempts + failovers + demoted + reasons.values.reduce(0, +) + (blankConfirmedOK ?? 0)
                + (AnalyticsStore.notNowSent.withLock { $0 } ? (notNow?.values.reduce(0, +) ?? 0) : 0)
                + (AnalyticsStore.livePromotionsSent.withLock { $0 } ? (live.map { $0.attempts + $0.held.values.reduce(0, +) } ?? 0) : 0)
        }
    }

    /// SDK 4.0.5: whether the promotions entries carry `live`. ON: the server accepts it
    /// (the schemas are closed, so a server without it answers 400
    /// and the whole delta is dropped). Off, `live` is still counted and kept with the day, and left out of its delta;
    /// turning it off is this one line. (A switch, not a constant, so the tests check both.)
    static let livePromotionsSent = Locked(true)

    /// SDK 4.0.5: whether the promotions entries carry `not_now` (a compile or load the
    /// device's lock or the app's leaving cut, counted apart from every failure). ON: the server accepts it
    /// from bodies of SDK 4.0.5 and later; its promotions schema is
    /// closed, so a server without it answers 400 and the whole delta is dropped. Off, it is still counted and kept
    /// with the day, and left out of its delta; turning it off is this one line. (A switch, not a constant, so the
    /// tests check both.)
    static let notNowSent = Locked(true)

    /// One UTC day's counts not sealed yet.
    struct Day: Codable, Equatable {
        var day: String
        var cohorts: [String: Cohort] = [:]
        /// App-reported (SDK 3.0.0): the ayahs recited per surah, the same values as `surahAyahs` (kept for readers of 2.x).
        var coverage: [String: Int] = [:]
        var downloads: [String: Download] = [:]   // "revision|build|profile"
        var launches = 0
        // app-reported (SDK 3.0.0): `reportRecited` and `reportChecks`
        var ayahs = 0
        var surahAyahs: [String: Int] = [:]
        /// SDK 4.1.0 (ANALYTICS_40.md 22.7): per ayah (`"<surah>:<ayah>"`), how many measured takes held it, counted in
        /// the step that adds the take's range to `ayahs` and `surah_ayahs`. Sent as `ayah_counts` (optional so a day
        /// saved by 4.0.5 decodes).
        var ayahCounts: [String: Int]?
        var words = 0
        var ruleChecks: [String: Int] = [:]
        var ruleFlags: [String: Int] = [:]
        var shareAsked = 0
        var shareYes = 0
        var shareNo = 0
        var promotions: [String: Promotion] = [:]   // "backend|revision|build|context"
        /// SDK 4.0: `ayahs` and `surah_ayahs` above are MEASURED from 4.0 on (17.1); the app's counts, the app's
        /// judgement and the new automatic counters are here.
        var v4: RecitedDay?
        /// SDK 4.0.2 (STEERING_40 34.6): the download counts of each `models` host this day, by host (at most 8). Sent as
        /// `hosts` while `AnalyticsStore.sendsHostCounts` is on (it is); off, they are left out of the day's delta when it
        /// is sealed.
        var hosts: [String: HostCount]?
        /// SDK 4.0.5 (API_40 37.4, 37.5): the API requests by host and route (`ApiCount.key`), and the time to a ready
        /// model. Sent while `AnalyticsStore.sendsApiCounts` is on.
        var api: [String: ApiCount]?
        var ready: ReadyCount?
        /// The `api` keys in the order this delta first counted them (37.4, as the reference's pending entries).
        var apiOrder: [String]?

        var isEmpty: Bool {
            cohorts.isEmpty && coverage.isEmpty && downloads.isEmpty && launches == 0 && ayahs == 0 && surahAyahs.isEmpty && words == 0
                && (ayahCounts?.isEmpty ?? true) && ruleChecks.isEmpty && shareAsked == 0 && shareYes == 0 && shareNo == 0 && promotions.isEmpty && (v4?.isEmpty ?? true)
                && ((hosts?.isEmpty ?? true) || !AnalyticsStore.sendsHostCounts.withLock { $0 })
                && (((api?.isEmpty ?? true) && ready == nil) || !AnalyticsStore.sendsApiCounts.withLock { $0 })
        }

        /// SDK 4.0.5 (API_40 37.4): an idle delta, whose only content would be `api` entries of the
        /// `events` route, none of them with a failure: an idle install's own sends. It is not sealed: its counts wait
        /// for a delta with other content (a count of PLATFORM_CLIENT 6, `hosts`, `ready`, another route's `api`), and
        /// at 00:00 UTC they are dropped, never sent alone. Without this, every send carried the counts of the send
        /// before it, and an install left open and idle posted at every send point forever.
        var isIdle: Bool {
            guard AnalyticsStore.sendsApiCounts.withLock({ $0 }), ready == nil, let a = api, !a.isEmpty,
                  a.values.allSatisfy({ $0.route == "events" && !$0.fail.values.contains { $0 > 0 } }) else { return false }
            var rest = self
            rest.api = nil
            rest.apiOrder = nil
            return rest.isEmpty
        }
    }

    /// A sealed delta: its body exactly as it is sent and resent.
    struct Sealed: Codable, Equatable {
        var reportID: String
        var day: String
        var seq: Int
        var body: Data
    }

    struct State: Codable {
        var open: [String: Day] = [:]
        var sealed: [Sealed] = []
        var seq = 0
        /// The rules the app reported checks for, by UTC day: at most 32 a day, kept with the day across its deltas
        /// (optional so a state saved by 2.x decodes).
        var rules: [String: [String]]?
        /// SDK 4.0: takes open in the Core's recited journal and not counted yet, by take id (17.6).
        var recitedPending: [String: PendingTake]?
        /// SDK 4.1.0 (ANALYTICS_40 22.8 item 4): the SDK's own blank takes, the last few, persisted before each goes into
        /// the Core's journal (a recovery leaves them as they are).
        var recitedBlanks: [String]?
        /// SDK 4.0: this install's own days (17.8, 17.9), and the analytics session that is open (`session_s`).
        var learner: LearnerJournal?
        var openSession: OpenAnalyticsSession?
        /// SDK 4.0.5 (STEERING_40 34.9.3 item 2, 34.9.4): per UTC day, the hosts an entry was sealed for (`day_first`, and
        /// 34.6's 8 hosts a day across all its sends), and the sends after a download made (34.9.3 item 5). Kept with the
        /// day's telemetry; optional so a state saved before decodes.
        var hostsSealed: [String: [String]]?
        var downloadSends: [String: Int]?
        /// SDK 4.0.5 (API_40 37.4): per UTC day, the (host, route) pairs counted (at most 12), each pair's (to, why) moves
        /// counted (at most 4), the routes an entry was sealed for (`day_first` per route), and whether a `ready` was.
        var apiPairs: [String: [String]]?
        var apiMoves: [String: [String: [String]]]?
        var apiRoutesSealed: [String: [String]]?
        var readySealed: [String]?
        /// SDK 4.0.5 (34.9.7 item 4): per UTC day, the (from, to, why) moves counted: at most 32 across the day's sends.
        var hostMoves: [String: [String]]?
    }

    /// SDK 4.0.5 (34.9.3 item 5, `DL_SENDS`): the most sends after a download a UTC day. A released build may not change it.
    static let downloadSendsPerDay = 4

    /// The counters besides sessions.
    enum Counter: Sendable {
        /// A cold start or a return to the foreground.
        case launch
        /// A consent sheet was shown, or the app's own UI was handed a consent ask.
        case shareAsked
        /// A grant from a sheet answer (the SDK's sheet or the app's own UI).
        case shareYes
        /// A decline from a sheet answer.
        case shareNo
    }

    /// Retries of unsent deltas on the timer: 1 minute, then 10 minutes, then the next launch or app switch.
    struct Backoff {
        var failures = 0
        var notBefore: Date?
    }

    struct Context: Sendable {
        var platform: String
        var sdkVersion: String
        var appVersion: String
        var deviceClass: String
        var soc: String?
        var osMajor: Int
        var ramTier: String
    }

    /// The session running now, kept on disk while it runs: if it is still there at the next launch, the session
    /// never finished (killed or crashed) and counts as aborted.
    struct OpenSession: Codable, Equatable {
        var cohort: TelemetryCohort
        var pid: Int32
    }

    /// The most distinct rules an app reports checks for in a UTC day; a later one is dropped.
    static let rulesPerDay = 32

    private let file: JSONFile<State>
    private let openFile: JSONFile<OpenSession>
    /// The ayahs counted and the ayahs judged in this Client's session (17.8 `repeat_ayahs`, 17.9 first and repeat).
    let sessionAyahs = Locked(Set<Int>())
    let judgedAyahs = Locked(Set<Int>())
    /// The groups of 17.8 and 17.9 the signed config switches off (`flags.metrics`), set at each send point.
    let metricsOff = Locked(Set<String>())
    /// SDK 4.1.0 (22.7.3 item 3): the most bytes a sealed body may have before more of its smallest ayah counts are
    /// dropped (`AyahCounts.bodyMax`; tests lower it).
    let bodyLimit = Locked(AyahCounts.bodyMax)
    /// R10: the learner's days in the Core's journal (set by the Client); nil keeps them in the state (`State.learner`).
    let learnerDays = Locked<(any LearnerDaysSource)?>(nil)
    private let state: Locked<State>
    private let sending = Locked(false)
    private let backoff = Locked(Backoff())
    private let enabled: Bool
    let context: Context
    private let saver = DispatchQueue(label: "ai.quranlab.analytics", qos: .utility)
    let clock: @Sendable () -> Date

    init(storage: URL, enabled: Bool, context: Context, clock: @escaping @Sendable () -> Date = { Date() }) {
        let f = JSONFile<State>(url: storage.appendingPathComponent("cloud/analytics-deltas.json"))
        file = f
        // unreadable is taken as not there here, because these are telemetry counts not yet sent: they are lost or
        // start again, and nothing of the learner's goes with them
        var s = f.read().takingUnreadableAsMissing
        if s == nil {
            // 2.0.0 kept whole days until they were complete: they are sealed under their own day at the next send point
            let legacy = JSONFile<[String: Day]>(url: storage.appendingPathComponent("cloud/analytics-v2.json"))
            var fresh = State()
            // unreadable is taken as not there here, for the same reason
            fresh.open = legacy.read().takingUnreadableAsMissing ?? [:]
            if !fresh.open.isEmpty { f.write(fresh) }
            legacy.delete()
            s = fresh
        }
        state = Locked(s ?? State())
        self.enabled = enabled
        self.clock = clock
        self.context = context
        openFile = JSONFile(url: storage.appendingPathComponent("cloud/session-open-v2.json"))
        recordAbortedSession()
        // an analytics session a killed process left open is closed now (17.8 `session_s`)
        if state.withLock({ $0.openSession != nil }) { closeSession() }
    }

    func markSessionOpen(_ c: TelemetryCohort) {
        guard enabled else { return }
        let f = openFile, o = OpenSession(cohort: c, pid: ProcessInfo.processInfo.processIdentifier)
        saver.async { f.write(o) }
    }

    func markSessionClosed() {
        let f = openFile
        saver.async { f.delete() }
    }

    func recordAbortedSession() {
        // unreadable is taken as not there here, because it only decides whether one aborted session is counted
        guard let o = openFile.read().takingUnreadableAsMissing, o.pid != ProcessInfo.processInfo.processIdentifier else { return }
        openFile.delete()
        record(.sessionAborted(cohort: o.cohort))
    }

    /// SDK 4.1.0: `day`, the UTC day to count into when it is not today's (a take's own day).
    func mutate(day: String? = nil, _ body: (inout Day, inout State) -> Void) {
        guard enabled else { return }
        let d = day ?? TelemetryDay.string(clock())
        state.withLock { s in
            var x = s.open[d] ?? Day(day: d)
            body(&x, &s)
            s.open[d] = x
        }
        let file = self.file, state = self.state
        saver.async { file.write(state.withLock { $0 }) }
    }

    /// The day's counts of one `models` host (34.6): hosts of the allow-list only (28.1), at most 8 a day, by their
    /// lower-case name.
    /// SDK 4.0.5 (API_40 37.4): the day's counts of one (host, route): hosts of the allow-list only, at most 12 pairs a
    /// day across all the day's sends (a request of a 13th is not counted).
    func apiCount(_ name: String, _ route: String, _ body: (inout ApiCount) -> Void) {
        let host = Endpoints.asciiLower(name)
        guard Endpoints.hostAllowed(host), ApiRoute.all.contains(route) else { return }
        let k = ApiCount.key(host, route)
        mutate { d, s in
            var pairs = s.apiPairs ?? [:]
            var today = pairs[d.day] ?? []
            if !today.contains(k) {
                guard today.count < ApiCount.pairsPerDay else { return }
                today.append(k)
                pairs[d.day] = today
                s.apiPairs = pairs
            }
            var m = d.api ?? [:]
            var c = m[k] ?? ApiCount(host: host, route: route)
            body(&c)
            m[k] = c
            d.api = m
            if !(d.apiOrder ?? []).contains(k) { d.apiOrder = (d.apiOrder ?? []) + [k] }
        }
    }

    /// 37.3 item 6: a move of a request of `route` from `host` to `to`: at most 4 (to, why) per (host, route) a day.
    private func apiMove(_ name: String, _ route: String, to: String, why: String) {
        let host = Endpoints.asciiLower(name), dest = Endpoints.asciiLower(to)
        guard dest != host, Endpoints.hostAllowed(dest), FailClass.keys.contains(why) else { return }
        let k = ApiCount.key(host, route), pair = dest + " " + why
        var allowed = false
        mutate { d, s in
            var moves = s.apiMoves ?? [:]
            var day = moves[d.day] ?? [:]
            var seen = day[k] ?? []
            if !seen.contains(pair) {
                guard seen.count < ApiCount.movesPerEntry else { return }
                seen.append(pair)
                day[k] = seen
                moves[d.day] = day
                s.apiMoves = moves
            }
            allowed = true
        }
        if allowed { apiCount(host, route) { $0.move(to: dest, why: why) } }
    }

    /// 34.9.7 items 1 and 4: a move of a model request from `host` to `to` for `why`, on the host left: `to` another host
    /// of the allow-list, `why` a class, `slow` or `hedge`; at most 32 (from, to, why) a day across its sends.
    private func modelMove(_ name: String, to: String, why: String) {
        let host = Endpoints.asciiLower(name), dest = Endpoints.asciiLower(to)
        guard dest != host, Endpoints.hostAllowed(dest), FailClass.moveWhy.contains(why) else { return }
        let triple = host + " " + dest + " " + why
        var allowed = false
        mutate { d, s in
            var m = s.hostMoves ?? [:]
            var day = m[d.day] ?? []
            if !day.contains(triple) {
                guard day.count < HostCount.movesMax else { return }
                day.append(triple)
                m[d.day] = day
                s.hostMoves = m
            }
            allowed = true
        }
        if allowed { hostCount(host) { $0.move(to: dest, why: why) } }
    }

    func hostCount(_ name: String, _ body: (inout HostCount) -> Void) {
        let host = Endpoints.asciiLower(name)
        guard Endpoints.hostAllowed(host) else { return }
        mutate { d, s in
            var m = d.hosts ?? [:]
            // 34.9.3 item 6: at most 8 hosts a day across all of the day's sends (the hosts sealed already count)
            let day = Set(m.keys).union(s.hostsSealed?[d.day] ?? [])
            guard day.contains(host) || day.count < HostCount.perDay else { return }
            var c = m[host] ?? HostCount()
            body(&c)
            m[host] = c
            d.hosts = m
        }
    }

    private func cohort(_ c: TelemetryCohort, _ body: (inout Cohort) -> Void) {
        mutate { d, _ in
            var x = d.cohorts[c.key] ?? Cohort(c)
            body(&x)
            d.cohorts[c.key] = x
        }
    }

    func waitForSave() { saver.sync {} }

    /// The state as it is now.
    var stateSnapshot: State { state.withLock { $0 } }

    /// Writes the state now (sealed deltas are on disk before they are sent).
    func saveNow() {
        let file = self.file, state = self.state
        saver.sync { file.write(state.withLock { $0 }) }
    }

    func count(_ c: Counter) {
        mutate { d, _ in
            switch c {
            case .launch: d.launches += 1
            case .shareAsked: d.shareAsked += 1
            case .shareYes: d.shareYes += 1
            case .shareNo: d.shareNo += 1
            }
        }
    }

    func record(_ event: AnalyticsEvent) {
        switch event {
        case .sessionFinished(let s):
            cohort(s.cohort) { c in
                c.sessions += 1
                c.minutes += s.audioSeconds / 60
                c.chunks += s.chunkSeconds.count
                for t in s.chunkSeconds {
                    c.latency[Histogram.index(t * 1000, Histogram.latency.1)] += 1
                    if s.chunkAudioSeconds > 0 { c.rtf[Histogram.index(t / s.chunkAudioSeconds, Histogram.rtf.1)] += 1 }
                }
                if s.throttled { c.throttledSessions += 1 }
                c.thermalTransitions += s.thermalTransitions
                if let ms = s.coldStartMs { c.coldStart[Histogram.index(ms, Histogram.startup.1)] += 1 }
                guard s.counts else {
                    // a take that was cancelled or failed
                    c.aborted += 1
                    return
                }
                c.takes = (c.takes ?? 0) + 1
                c.audioMs = (c.audioMs ?? 0) + s.audioMs
                c.speechMs = (c.speechMs ?? 0) + s.speechFrames * SpeechTracker.frameMs
                c.silenceMs = (c.silenceMs ?? 0) + s.silenceFrames * SpeechTracker.frameMs
                c.computeMicroseconds = (c.computeMicroseconds ?? 0) + s.computeMicroseconds
                var t = c.tokens ?? [:]
                for (k, v) in s.tokens where v > 0 { t[k, default: 0] += v }
                c.tokens = t
                for m in s.margins { c.margin[Histogram.index(m, Histogram.margin.1)] += 1 }
                for v in s.confidences { c.confidence[Histogram.index(v, Histogram.confidence.1)] += 1 }
            }
            recordTake(s)
        case .sessionAborted(let co):
            cohort(co) { c in
                c.sessions += 1
                c.aborted += 1
            }
        case .modelLoaded(_, let ms, let co):
            cohort(co) { $0.modelLoad[Histogram.index(ms, Histogram.startup.1)] += 1 }
        case .selfTest(let passed, let co):
            cohort(co) { c in if passed { c.selfTestPass += 1 } else { c.selfTestFail += 1 } }
        case .fallback(let reason, let co):
            cohort(co) { $0.fallbacks[reason.rawValue, default: 0] += 1 }
        case .download(let rev, let build, let profile, let bytes, let ok, let resumed, let failure, let continuity):
            let k = "\(rev)|\(build)|\(profile)"
            mutate { d, _ in
                var x = d.downloads[k] ?? Download()
                x.bytes += bytes
                if ok { x.success += 1 } else { x.failed += 1 }
                if resumed { x.resumed += 1 }
                if !ok, let failure { x.failureReasons = (x.failureReasons ?? [:]).merging([failure.rawValue: 1], uniquingKeysWith: +) }
                // SDK 4.0.5 (38.8): with the download, at once
                if let continuity, !continuity.isEmpty { x.add(continuity) }
                d.downloads[k] = x
            }
        case .modelHost(let sample):
            // hosts of the allow-list only (28.1), at most 8 a day, by their lower-case name
            hostCount(sample.host) { $0.add(sample) }
        case .modelSplit(let host, let field, let n):
            hostCount(host) { $0.split(field, n) }
        case .modelWasted(let host, let bytes):
            hostCount(host) { $0.wastedBytes += max(0, bytes) }
        case .modelMove(let host, let to, let why):
            modelMove(host, to: to, why: why)
        case .modelOutcome(let host, let field, let cls):
            hostCount(host) { $0.ended(field, cls: cls) }
        case .apiCall(let s):
            apiCount(s.host, s.route) { $0.add(s) }
        case .apiMove(let host, let route, let to, let why):
            apiMove(host, route, to: to, why: why)
        case .ready(let r):
            mutate { d, _ in
                var x = d.ready ?? ReadyCount()
                x.add(r)
                d.ready = x
            }
        case .modelArm(let host, let acted, let failed):
            hostCount(host) { c in
                if acted { c.armActed[failed ? 1 : 0] += 1 } else { c.armCount[failed ? 1 : 0] += 1 }
            }
        case .promotion(let t):
            let k = "\(t.backend)|\(t.revision)|\(t.build)|\(t.context)"
            mutate { d, _ in
                var p = d.promotions[k] ?? Promotion(backend: t.backend, revision: t.revision, context: t.context)
                if !t.build.isEmpty { p.build = t.build }
                switch t.kind {
                case .attempt(let promoted, let stage, let reason, let compileMs, let speedup):
                    p.attempts += 1
                    if promoted { p.promoted += 1 }
                    if !promoted, let stage, [.download, .compile, .warmup, .golden].contains(stage) { p.failedAt[stage.rawValue, default: 0] += 1 }
                    if !promoted, let reason { p.reasons[reason.rawValue, default: 0] += 1 }
                    if let compileMs { p.compileMs[Histogram.index(compileMs, Histogram.compileMs.1)] += 1 }
                    if let speedup { p.speedup[Histogram.speedupIndex(speedup)] += 1 }
                case .demoted(let reason):
                    p.reasons[reason.rawValue, default: 0] += 1
                    // a deny-list match is not a demotion (reasons.denylist only)
                    if reason == .failover { p.demoted += 1 }
                case .failover(let cause, let stallMs):
                    p.failovers += 1
                    p.failoverCauses[cause.rawValue, default: 0] += 1
                    p.failoverStall[Histogram.index(stallMs, Histogram.stallMs.1)] += 1
                case .blankConfirmedOK:
                    p.blankConfirmedOK = (p.blankConfirmedOK ?? 0) + 1
                case .slowerThanCPU(let acc, let cpu, let compileMs):
                    p.attempts += 1
                    p.reasons[PromotionReason.slowerThanCPU.rawValue, default: 0] += 1
                    if let compileMs { p.compileMs[Histogram.index(compileMs, Histogram.compileMs.1)] += 1 }
                    if acc > 0 { p.speedup[Histogram.speedupIndex(cpu / acc)] += 1 }
                    let pair = [acc, cpu].map { ($0 * 10).rounded() / 10 }
                    p.slowerThanCPU = Array(((p.slowerThanCPU ?? []) + [pair]).prefix(8))
                case .notNow(_, let why):
                    var n = p.notNow ?? [:]
                    n[why, default: 0] += 1
                    p.notNow = n
                case .live(let tally):
                    // a take's tally at once: its attempt with its outcome and its swap's latency (a delta never holds
                    // an outcome without its attempt)
                    var l = p.live ?? LiveDay()
                    l.add(tally)
                    p.live = l
                }
                d.promotions[k] = p
            }
        }
    }

    /// The app's own judge results (app-reported): how often a rule was checked and how often flagged. A call with
    /// `checked` 0 counts nothing and takes no place among the day's rules. At most 32 distinct rules a UTC day, kept
    /// with the day across its deltas: a call for a 33rd counts nothing. `word` also counts the day's words.
    func reportChecks(rule: String, checked: Int, flagged: Int) {
        guard checked > 0 else { return }
        mutate { d, s in
            var seen = s.rules?[d.day] ?? []
            if !seen.contains(rule) {
                guard seen.count < Self.rulesPerDay else { return }
                seen.append(rule)
                var all = s.rules ?? [:]
                // only the days that can still be counted are kept
                all = all.filter { $0.key >= d.day }
                all[d.day] = seen
                s.rules = all
            }
            d.ruleChecks[rule, default: 0] += checked
            if flagged > 0 { d.ruleFlags[rule, default: 0] += flagged }
            if rule == "word" { d.words += checked }
        }
    }

    /// Where the learner recited in a take that ended with its Heads, as the app reported it, for a take the detector
    /// counted nothing for (17.1): `app_ayahs` and `app_surah_ayahs`. SDK 4.0: `ayahs` and `surah_ayahs` are the
    /// measured counts and `coverage` is not sent.
    func reportRecited(surah: Int, ayahFrom: Int, ayahTo: Int) {
        guard (1...114).contains(surah), ayahFrom >= 1, ayahTo >= ayahFrom else { return }
        count(take: nil, measured: nil, report: SessionShared.Recited(surah: surah, ayahFrom: ayahFrom, ayahTo: ayahTo), late: false)
    }

    /// Counted and not sealed yet, by day, for tests and for a host that shows what is sent.
    var pending: [Day] { state.withLock { Array($0.open.values) }.sorted { $0.day < $1.day } }

    /// Sealed deltas not sent yet, oldest first.
    var sealed: [Sealed] {
        state.withLock { $0.sealed }.sorted { (a: Sealed, b: Sealed) -> Bool in a.day != b.day ? a.day < b.day : a.seq < b.seq }
    }

    static func clip(_ n: Int) -> Int { max(0, min(10_000_000, n)) }
    static func hist(_ names: [String], _ v: [Int]) -> [String: Int] {
        Dictionary(uniqueKeysWithValues: zip(names, v.map(clip)))
    }

    /// A rule key the server takes: `^[a-z][a-z0-9_]{0,23}$`.
    static func ruleKey(_ k: String) -> Bool {
        let u = Array(k.utf8)
        guard (1...24).contains(u.count), (97...122).contains(u[0]) else { return false }
        return u.allSatisfy { (c: UInt8) -> Bool in (97...122).contains(c) || (48...57).contains(c) || c == 95 }
    }

    static func isBuild(_ s: String) -> Bool { s.range(of: "^[0-9a-f]{40}$", options: .regularExpression) != nil }

    /// 16 random bytes, 32 lower-case hex: drawn per delta, never per install or user.
    static func reportID() -> String {
        var g = SystemRandomNumberGenerator()
        return (0..<16).map { (_: Int) -> String in String(format: "%02x", UInt8.random(in: 0...255, using: &g)) }.joined()
    }

    /// The fields the app reports itself, in the order `reported` lists them. SDK 4.0 (17.1): `ayahs` and
    /// `surah_ayahs` are measured by the SDK and never listed; the app's ranges are `app_ayahs` and
    /// `app_surah_ayahs`; `coverage` is not sent.
    static let appReported = ["app_ayahs", "app_surah_ayahs", "words", "rule_checks", "rule_flags", "judged", "judged_surah_ayahs",
                              "correct_surah_ayahs", "judged_tenure", "trend"]

    /// The v2 body of one delta as SDK 3.0.0 sends it (a closed schema on the server: exactly these fields; zero
    /// counts and empty objects left out; `report_id` always). Cohorts beyond 16 are merged into the 16 largest by
    /// sessions (the extras' counts go to the largest). `reported` lists exactly those of the six app-reported fields
    /// that this body carries, and is absent when it carries none: it is built here, from the body, so the two cannot
    /// disagree.
    /// SDK 4.1.0: `ayahKeep`, the most `ayah_counts` keys (22.7.3; fewer when the body would be over its bytes).
    func payload(_ d: Day, reportID: String, sealedBefore: Set<String> = [], apiRoutesBefore: Set<String> = [],
                 readyBefore: Bool = false, apiOrder: [String] = [], ayahKeep: Int = AyahCounts.maxKeys) -> [String: Any] {
        var cs = d.cohorts.values.sorted { ($0.sessions, $0.cohort.key) > ($1.sessions, $1.cohort.key) }
        if cs.count > 16 {
            for extra in cs[16...] { cs[0].merge(extra) }
            cs = Array(cs[..<16])
        }
        var cohorts: [[String: Any]] = []
        for c in cs {
            var fallbacks: [String: Int] = [:]
            for r in FallbackReason.allCases { fallbacks[r.rawValue] = Self.clip(c.fallbacks[r.rawValue] ?? 0) }
            var o: [String: Any] = [:]
            o["revision"] = String(c.cohort.revision.prefix(64))
            if Self.isBuild(c.cohort.build) { o["build"] = c.cohort.build }
            o["context"] = c.cohort.context
            o["backend"] = c.cohort.backend
            o["sessions"] = Self.clip(c.sessions)
            o["minutes"] = (c.minutes * 1000).rounded() / 1000
            o["chunks"] = Self.clip(c.chunks)
            o["aborted"] = Self.clip(c.aborted)
            o["fallbacks"] = fallbacks
            o["self_test"] = ["pass": Self.clip(c.selfTestPass), "fail": Self.clip(c.selfTestFail)]
            o["latency_ms"] = Self.hist(Histogram.latency.0, c.latency)
            o["rtf"] = Self.hist(Histogram.rtf.0, c.rtf)
            o["cold_start_ms"] = Self.hist(Histogram.startup.0, c.coldStart)
            o["model_load_ms"] = Self.hist(Histogram.startup.0, c.modelLoad)
            o["thermal"] = ["transitions": Self.clip(c.thermalTransitions), "throttled_sessions": Self.clip(c.throttledSessions)]
            o["margin"] = Self.hist(Histogram.margin.0, c.margin)
            o["confidence"] = Self.hist(Histogram.confidence.0, c.confidence)
            for (k, v) in Self.inferenceCounters(c) { o[k] = v }
            cohorts.append(o)
        }
        var device: [String: Any] = ["class": context.deviceClass, "os_major": context.osMajor, "ram_tier": context.ramTier]
        if let soc = context.soc { device["soc"] = soc }
        var downloads: [[String: Any]] = []
        for (k, v) in d.downloads.sorted(by: { $0.key < $1.key }) {
            let p = k.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            var o: [String: Any] = ["revision": String(p[0].prefix(64)), "bytes": v.bytes]
            if p.count > 2, Self.isBuild(p[1]) { o["build"] = p[1] }
            o["profile"] = p.count > 2 ? p[2] : p.count > 1 ? p[1] : "apple"
            o["success"] = Self.clip(v.success)
            o["failed"] = Self.clip(v.failed)
            o["resumed"] = Self.clip(v.resumed)
            if let r = v.failureReasons, !r.isEmpty { o["failure_reasons"] = r.mapValues { Self.clip($0) } }
            // SDK 4.0.5 (38.8): behind their switch (off until the server takes them), each left out when 0
            if Self.sendsContinuity.withLock({ $0 }) {
                if let n = v.resumedKB, n > 0 { o["resumed_kb"] = Self.clip(n) }
                if let m = v.resumeMs, m.count == ContinuityRules.resumeMsBounds.count + 1, m.contains(where: { $0 > 0 }) {
                    o["resume_ms"] = m.map { Self.clip($0) }
                }
                if let c = v.continued?.filter({ $0.value > 0 }), !c.isEmpty { o["continued"] = c.mapValues { Self.clip($0) } }
                if let n = v.handed, n > 0 { o["handed"] = Self.clip(n) }
                if let r = v.restarted?.filter({ $0.value > 0 }), !r.isEmpty { o["restarted"] = r.mapValues { Self.clip($0) } }
            }
            downloads.append(o)
        }
        var p: [String: Any] = ["v": 2, "day": d.day, "product": "apple", "platform": context.platform, "sdk_version": context.sdkVersion,
                                "app_version": context.appVersion, "device": device, "cohorts": cohorts, "downloads": downloads]
        p["report_id"] = reportID
        if d.launches > 0 { p["launches"] = Self.clip(d.launches) }
        // the app-reported counters, each left out when zero or empty
        if d.ayahs > 0 { p["ayahs"] = Self.clip(d.ayahs) }
        func surahs(_ m: [String: Int]) -> [String: Int] {
            var out: [String: Int] = [:]
            for (k, v) in m {
                if let n = Int(k), (1...114).contains(n), v > 0 { out[String(n)] = min(1_000_000, v) }
            }
            return out
        }
        let perSurah = surahs(d.surahAyahs)
        if !perSurah.isEmpty { p["surah_ayahs"] = perSurah }
        // SDK 4.1.0 (ANALYTICS_40.md 22.7): per ayah, how many measured takes of this delta held it, at most 2,000 keys,
        // and how many ayahs that left out; SDK-measured, so never listed in `reported`
        let perAyah = AyahCounts.wire(d.ayahCounts ?? [:], keep: ayahKeep)
        if !perAyah.counts.isEmpty {
            p["ayah_counts"] = perAyah.counts
            if perAyah.dropped > 0 { p["ayah_counts_dropped"] = perAyah.dropped }
        }
        if d.words > 0 { p["words"] = Self.clip(d.words) }
        // at most 32 rules, the most checked first; a flag count never above its check count
        let rules = d.ruleChecks.filter { (e: (key: String, value: Int)) -> Bool in e.value > 0 && Self.ruleKey(e.key) }
            .sorted { (a: (key: String, value: Int), b: (key: String, value: Int)) -> Bool in a.value != b.value ? a.value > b.value : a.key < b.key }
            .prefix(Self.rulesPerDay)
        var ruleChecks: [String: Int] = [:], ruleFlags: [String: Int] = [:]
        for e in rules {
            ruleChecks[e.key] = Self.clip(e.value)
            let f = min(d.ruleFlags[e.key] ?? 0, e.value)
            if f > 0 { ruleFlags[e.key] = Self.clip(f) }
        }
        if !ruleChecks.isEmpty { p["rule_checks"] = ruleChecks }
        if !ruleFlags.isEmpty { p["rule_flags"] = ruleFlags }
        if let v = d.v4 { for (k, value) in v.fields(off: metricsOff.withLock { $0 }) { p[k] = value } }
        let reported = Self.appReported.filter { p[$0] != nil }
        if !reported.isEmpty { p["reported"] = reported }
        if d.shareAsked > 0 { p["share_asked"] = Self.clip(d.shareAsked) }
        if d.shareYes > 0 { p["share_yes"] = Self.clip(d.shareYes) }
        if d.shareNo > 0 { p["share_no"] = Self.clip(d.shareNo) }
        let promotions = Self.promotions(d.promotions)
        if !promotions.isEmpty { p["promotions"] = promotions }
        // SDK 4.0.2 (STEERING_40 34.6): behind its switch (on)
        if Self.sendsHostCounts.withLock({ $0 }), let h = d.hosts {
            let hosts = HostCount.body(h, sealedBefore: sealedBefore)
            if !hosts.isEmpty { p["hosts"] = hosts }
        }
        // SDK 4.0.5 (API_40 37.4, 37.5): behind their switch (on)
        if Self.sendsApiCounts.withLock({ $0 }) {
            let api = Self.apiBody(d.api ?? [:], order: apiOrder, routesBefore: apiRoutesBefore)
            if !api.isEmpty { p["api"] = api }
            if let r = d.ready { p["ready"] = r.body(dayFirst: !readyBefore) }
        }
        return p
    }

    /// The day's `api` (37.4): hosts of the allow-list, at most 12 entries, in the order the day first counted them
    /// (`order`, the day's pairs); `day_first` 1 on the first entry of a route the day seals, whichever host it names.
    static func apiBody(_ counts: [String: ApiCount], order: [String], routesBefore: Set<String>) -> [[String: Any]] {
        var seen = routesBefore
        func rank(_ c: ApiCount) -> Int { order.firstIndex(of: ApiCount.key(c.host, c.route)) ?? Int.max }
        return counts.values.filter { Endpoints.hostAllowed($0.host) && $0.requests > 0 }
            .sorted { (rank($0), $0.host, $0.route) < (rank($1), $1.host, $1.route) }
            .prefix(ApiCount.pairsPerDay)
            .map { c in
                let first = !seen.contains(c.route)
                seen.insert(c.route)
                return c.entry(dayFirst: first)
            }
    }

    /// SDK 4.0.5 (34.9.2 item 2): the body of the send after a download: the v2 body's head, `cohorts: []`, a fresh
    /// `report_id`, and `hosts`, and nothing else.
    func hostsPayload(day: String, hosts: [String: HostCount], reportID: String, sealedBefore: Set<String>) -> [String: Any] {
        var device: [String: Any] = ["class": context.deviceClass, "os_major": context.osMajor, "ram_tier": context.ramTier]
        if let soc = context.soc { device["soc"] = soc }
        return ["v": 2, "day": day, "product": "apple", "platform": context.platform, "sdk_version": context.sdkVersion,
                "app_version": context.appVersion, "device": device, "cohorts": [Any](), "report_id": reportID,
                "hosts": HostCount.body(hosts, sealedBefore: sealedBefore)]
    }

    /// The hosts `body` carries (from its JSON, so it is what goes out).
    private static func hostsIn(_ body: [String: Any]) -> [String] {
        ((body["hosts"] as? [[String: Any]]) ?? []).compactMap { $0["host"] as? String }
    }

    /// The SDK-measured counters of SDK 3.0.0 for one cohort, each left out when zero: `takes`, `audio_s`, `speech_s`,
    /// `silence_s` (whole milliseconds, sent as seconds), `tokens` per CTC head, and `compute_s` (whole microseconds,
    /// rounded to milliseconds, sent as seconds).
    static func inferenceCounters(_ c: Cohort) -> [String: Any] {
        var o: [String: Any] = [:]
        func seconds(_ ms: Int) -> Double { Double(ms) / 1000 }
        if let n = c.takes, n > 0 { o["takes"] = clip(n) }
        if let ms = c.audioMs, ms > 0 { o["audio_s"] = seconds(ms) }
        if let ms = c.speechMs, ms > 0 { o["speech_s"] = seconds(ms) }
        if let ms = c.silenceMs, ms > 0 { o["silence_s"] = seconds(ms) }
        let tokens = (c.tokens ?? [:]).filter { $0.value > 0 }.mapValues(clip)
        if !tokens.isEmpty { o["tokens"] = tokens }
        if let us = c.computeMicroseconds, us > 0 {
            let ms = (us + 500) / 1000
            if ms > 0 { o["compute_s"] = seconds(ms) }
        }
        return o
    }

    /// The `promotions` array: at most 8 entries (the busiest), zero counts and empty objects left out, an entry with
    /// nothing counted left out.
    static func promotions(_ all: [String: Promotion]) -> [[String: Any]] {
        func counts(_ m: [String: Int]) -> [String: Int] { m.filter { $0.value > 0 }.mapValues(clip) }
        func hist(_ names: [String], _ v: [Int]) -> [String: Int] {
            var o: [String: Int] = [:]
            for (n, x) in zip(names, v) where x > 0 { o[n] = clip(x) }
            return o
        }
        var out: [[String: Any]] = []
        let ranked = all.values.filter { $0.activity > 0 }
            .sorted { (a: Promotion, b: Promotion) -> Bool in a.activity != b.activity ? a.activity > b.activity : (a.revision, a.context) < (b.revision, b.context) }
        for e in ranked.prefix(8) {
            var o: [String: Any] = ["backend": e.backend, "revision": String(e.revision.prefix(64)), "context": e.context]
            if let b = e.build, isBuild(b) { o["build"] = b }
            if e.attempts > 0 { o["attempts"] = clip(e.attempts) }
            if e.promoted > 0 { o["promoted"] = clip(e.promoted) }
            let fields: [(String, [String: Int])] = [
                ("failed_at", counts(e.failedAt)), ("reasons", counts(e.reasons)),
                ("compile_ms", hist(Histogram.compileMs.0, e.compileMs)), ("speedup", hist(Histogram.speedupNames, e.speedup)),
                ("failover_causes", counts(e.failoverCauses)), ("failover_stall_ms", hist(Histogram.stallMs.0, e.failoverStall)),
            ]
            for (k, v) in fields where !v.isEmpty { o[k] = v }
            if e.failovers > 0 { o["failovers"] = clip(e.failovers) }
            if e.demoted > 0 { o["demoted"] = clip(e.demoted) }
            if let n = e.blankConfirmedOK, n > 0 { o["blank_confirmed_ok"] = clip(n) }
            // SDK 4.0: each attempt that stayed on the CPU engine, the accelerator slower, with both medians (ms)
            if let s = e.slowerThanCPU, !s.isEmpty {
                o["slower_than_cpu"] = s.prefix(8).compactMap { (x: [Double]) -> [String: Double]? in
                    x.count == 2 ? ["accelerator_ms": min(600_000, max(0, x[0])), "cpu_ms": min(600_000, max(0, x[1]))] : nil
                }
            }
            // SDK 4.0.5 (30.9): left out when no take of the key that day had a live promotion or was held from one,
            // and while the switch is off (`livePromotionsSent`, on)
            if livePromotionsSent.withLock({ $0 }), let l = e.live, !l.isEmpty { o["live"] = l.object }
            // SDK 4.0.5 (21.7): left out when no cut was counted, and while the switch is off (`notNowSent`, on)
            if notNowSent.withLock({ $0 }), let n = e.notNow, !n.isEmpty { o["not_now"] = counts(n) }
            out.append(o)
        }
        return out
    }
    /// Seals the open counts of every day into deltas (each its own day, a fresh report id), saved before anything is
    /// sent; deltas and counts older than 7 days go unsent. Returns how many were sealed.
    /// SDK 4.0.5: `only`, the days to seal (nil: every day).
    @discardableResult
    func seal(only: Set<String>? = nil) -> Int {
        let oldest = TelemetryDay.string(clock().addingTimeInterval(-7 * 86_400))
        let off = metricsOff.withLock { $0 }
        let days = learnerDays.withLock { $0 }
        var core = days?.read()
        var toCore: [(sealed: String?, trendWeek: String?)] = []
        let today = TelemetryDay.string(clock())
        let made = state.withLock { s -> Int in
            var n = 0
            for k in s.open.keys.sorted() where only?.contains(k) ?? true {
                guard var d = s.open[k] else { continue }
                s.open[k] = nil
                guard d.day >= oldest, !d.isEmpty else { continue }
                // 37.4: an idle delta is not sealed: today's waits, still open, for other content or a failure; an
                // earlier day's (00:00 UTC has passed) is dropped
                if d.isIdle {
                    if k >= today { s.open[k] = d }
                    continue
                }
                // 17.8, 17.9: the learner facts of an active day and the week's trend, once, in this same write
                toCore.append(Self.sealFacts(&d, &s, off: off, core: &core))
                let id = Self.reportID()
                // 34.9.4: `day_first` 1 only for a host no earlier body of the day carried; 37.3 item 7: per route for `api`
                let before = Set(s.hostsSealed?[d.day] ?? [])
                let routesBefore = Set(s.apiRoutesSealed?[d.day] ?? [])
                let readyBefore = s.readySealed?.contains(d.day) ?? false
                let order = d.apiOrder ?? s.apiPairs?[d.day] ?? []
                var p = payload(d, reportID: id, sealedBefore: before, apiRoutesBefore: routesBefore, readyBefore: readyBefore, apiOrder: order)
                guard var body = try? JSONSerialization.data(withJSONObject: p, options: [.sortedKeys]) else { continue }
                // SDK 4.1.0 (22.7.3 item 3): a body over 65,536 bytes drops more of the smallest ayah counts until it
                // fits (an entry is at least 8 bytes, `"1:1":1,`)
                let limit = bodyLimit.withLock { $0 }
                while body.count > limit, let c = p["ayah_counts"] as? [String: Int], !c.isEmpty {
                    let keep = max(0, c.count - max(1, (body.count - limit + 7) / 8))
                    p = payload(d, reportID: id, sealedBefore: before, apiRoutesBefore: routesBefore, readyBefore: readyBefore, apiOrder: order,
                                ayahKeep: keep)
                    guard let smaller = try? JSONSerialization.data(withJSONObject: p, options: [.sortedKeys]) else { break }
                    body = smaller
                }
                s.seq += 1
                s.sealed.append(Sealed(reportID: id, day: d.day, seq: s.seq, body: body))
                Self.noteSealed(&s, day: d.day, hosts: Self.hostsIn(p))
                Self.noteApiSealed(&s, day: d.day, body: p)
                n += 1
            }
            s.sealed.removeAll { $0.day < oldest }
            Self.forgetOld(&s, before: oldest)
            return n
        }
        saveNow()
        // R10: the days sealed and the trends sent, into the Core's journal once the deltas that carry them are saved
        if let days {
            for x in toCore {
                if let day = x.sealed { days.seal(utc: day) }
                if let w = x.trendWeek { days.trendSent(week: w) }
            }
        }
        return made
    }

    private static func noteSealed(_ s: inout State, day: String, hosts: [String]) {
        guard !hosts.isEmpty else { return }
        var m = s.hostsSealed ?? [:]
        var x = m[day] ?? []
        for h in hosts where !x.contains(h) { x.append(h) }
        m[day] = x
        s.hostsSealed = m
    }

    private static func forgetOld(_ s: inout State, before oldest: String) {
        s.hostsSealed = s.hostsSealed?.filter { $0.key >= oldest }
        s.downloadSends = s.downloadSends?.filter { $0.key >= oldest }
        s.apiPairs = s.apiPairs?.filter { $0.key >= oldest }
        s.apiMoves = s.apiMoves?.filter { $0.key >= oldest }
        s.apiRoutesSealed = s.apiRoutesSealed?.filter { $0.key >= oldest }
        s.readySealed = s.readySealed?.filter { $0 >= oldest }
        s.hostMoves = s.hostMoves?.filter { $0.key >= oldest }
    }

    /// The routes and the `ready` a sealed body carried (37.3 item 7, 37.5 item 6).
    private static func noteApiSealed(_ s: inout State, day: String, body: [String: Any]) {
        let routes = ((body["api"] as? [[String: Any]]) ?? []).compactMap { $0["route"] as? String }
        if !routes.isEmpty {
            var m = s.apiRoutesSealed ?? [:]
            var x = m[day] ?? []
            for r in routes where !x.contains(r) { x.append(r) }
            m[day] = x
            s.apiRoutesSealed = m
        }
        if body["ready"] != nil {
            var x = s.readySealed ?? []
            if !x.contains(day) { x.append(day) }
            s.readySealed = x
        }
    }

    /// SDK 4.0.5 (STEERING_40 34.9.2, 34.9.3): a download ended (its files in place, or its failure told to its caller).
    /// The open counts of every earlier day are sealed as their last deltas (a delta never spans midnight); then
    /// today's host counts, when there are any and the day's sends after a download are fewer than 4, are sealed alone
    /// (`hostsPayload`) and start again from zero. Every other count of today stays for the next send point. True when
    /// a body was sealed for the download.
    @discardableResult
    func sealAfterDownload() -> Bool {
        guard enabled else { return false }
        let today = TelemetryDay.string(clock())
        // the days before today close as at any send point (their deltas carry everything they counted)
        let earlier = state.withLock { s in s.open.keys.filter { $0 < today } }
        if !earlier.isEmpty { seal(only: Set(earlier)) }
        let made = state.withLock { s -> Bool in
            guard var d = s.open[today], let hosts = d.hosts, !hosts.isEmpty else { return false }
            let sends = s.downloadSends?[today] ?? 0
            guard sends < Self.downloadSendsPerDay else { return false }
            let id = Self.reportID()
            let before = Set(s.hostsSealed?[today] ?? [])
            let p = hostsPayload(day: today, hosts: hosts, reportID: id, sealedBefore: before)
            guard !Self.hostsIn(p).isEmpty, let body = try? JSONSerialization.data(withJSONObject: p, options: [.sortedKeys]) else { return false }
            d.hosts = nil
            s.open[today] = d
            s.seq += 1
            s.sealed.append(Sealed(reportID: id, day: today, seq: s.seq, body: body))
            Self.noteSealed(&s, day: today, hosts: Self.hostsIn(p))
            var ds = s.downloadSends ?? [:]
            ds[today] = sends + 1
            s.downloadSends = ds
            return true
        }
        saveNow()
        return made
    }

    /// A send point: seals what was counted, then sends every sealed delta, oldest first. 202 deletes it; a refusal
    /// (400, 413) drops it; a retryable failure (network, 5xx, 429, 401 after a new token) keeps it and the rest for
    /// later, the same bytes. Returns how many the server accepted.
    /// SDK 4.0.5: `sealing` false sends what is sealed already and seals nothing (the send after a download, 34.9.2).
    func flush(sealing: Bool = true, send: (Data) async throws(CloudError) -> Void) async -> Int {
        if sealing { seal() }
        let mine = sending.withLock { (busy: inout Bool) -> Bool in
            if busy { return false }
            busy = true
            return true
        }
        guard mine else { return 0 }
        var sent = 0
        var tried = Set<String>()
        var kept = false
        while true {
            let next: Sealed? = sealed.first { !tried.contains($0.reportID) }
            guard let r = next else { break }
            tried.insert(r.reportID)
            var keep = false
            do throws(CloudError) {
                try await send(r.body)
                sent += 1
            } catch {
                keep = error.retryable
            }
            if keep {
                kept = true
                break
            }
            state.withLock { s in s.sealed.removeAll { $0.reportID == r.reportID } }
        }
        let now = clock()
        backoff.withLock { b in
            if kept {
                b.failures += 1
                b.notBefore = b.failures == 1 ? now.addingTimeInterval(60) : b.failures == 2 ? now.addingTimeInterval(600) : nil
            } else {
                b = Backoff()
            }
        }
        saveNow()
        sending.withLock { $0 = false }
        return sent
    }

    /// The timer may retry unsent deltas now (1 minute after a failure, then 10 minutes; after that only the next send
    /// point of the app's life cycle does).
    func retryDue(_ now: Date) -> Bool {
        guard state.withLock({ !$0.sealed.isEmpty }) else { return false }
        return backoff.withLock { b -> Bool in
            if b.failures == 0 { return true }
            guard let t = b.notBefore else { return false }
            return now >= t
        }
    }

    /// Drops everything queued (the signed config's `flags.analytics` is false).
    func dropAll() {
        state.withLock { $0 = State() }
        let file = self.file
        saver.async { file.delete() }
    }
}

extension AnalyticsStore.Day {
    /// Days saved by SDK 2.0.0 lack the 2.0.1 counters.
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        day = try c.decode(String.self, forKey: .day)
        cohorts = try c.decodeIfPresent([String: AnalyticsStore.Cohort].self, forKey: .cohorts) ?? [:]
        coverage = try c.decodeIfPresent([String: Int].self, forKey: .coverage) ?? [:]
        downloads = try c.decodeIfPresent([String: AnalyticsStore.Download].self, forKey: .downloads) ?? [:]
        launches = try c.decodeIfPresent(Int.self, forKey: .launches) ?? 0
        ayahs = try c.decodeIfPresent(Int.self, forKey: .ayahs) ?? 0
        surahAyahs = try c.decodeIfPresent([String: Int].self, forKey: .surahAyahs) ?? [:]
        ayahCounts = try? c.decodeIfPresent([String: Int].self, forKey: .ayahCounts)
        words = try c.decodeIfPresent(Int.self, forKey: .words) ?? 0
        ruleChecks = try c.decodeIfPresent([String: Int].self, forKey: .ruleChecks) ?? [:]
        ruleFlags = try c.decodeIfPresent([String: Int].self, forKey: .ruleFlags) ?? [:]
        shareAsked = try c.decodeIfPresent(Int.self, forKey: .shareAsked) ?? 0
        shareYes = try c.decodeIfPresent(Int.self, forKey: .shareYes) ?? 0
        shareNo = try c.decodeIfPresent(Int.self, forKey: .shareNo) ?? 0
        promotions = try c.decodeIfPresent([String: AnalyticsStore.Promotion].self, forKey: .promotions) ?? [:]
        v4 = try? c.decodeIfPresent(RecitedDay.self, forKey: .v4)
        // SDK 4.0.5 (34.9.3 item 2): the day's host counts survive a restart. Until 4.0.5 they were left out here, so the
        // counts of a day not sealed yet were lost when the process ended
        hosts = try? c.decodeIfPresent([String: HostCount].self, forKey: .hosts)
        api = try? c.decodeIfPresent([String: ApiCount].self, forKey: .api)
        ready = try? c.decodeIfPresent(ReadyCount.self, forKey: .ready)
    }
}

/// UTC day strings, the finest time anything the SDK sends carries.
enum TelemetryDay {
    static func string(_ date: Date = Date()) -> String { Day.string(date) }
}

/// An error report: the error's code and where it happened, never a message, a path, audio or an identifier.
struct IssueReport: Codable, Equatable, Sendable {
    var day: String
    var platform: String
    var sdk_version: String
    var app_version: String
    var os_version: String
    var device_class: String
    var backend: String?
    var revision: String?
    var kind: String
    var code: String
    /// Accelerator incidents only (`accelerator_failover`, `promotion_failed`): the path-stripped error message and
    /// the closed detail object.
    var message: String?
    var detail: IncidentDetail?
}

/// Error reports waiting to be sent: a capped queue on disk, at most one report per signature per day, flushed on
/// launch and shortly after a report is added.
final class IssueQueue: Sendable {
    private let file: JSONFile<[IssueReport]>
    private let items: Locked<[IssueReport]>
    let cap: Int

    init(storage: URL, cap: Int = 50) {
        file = JSONFile(url: storage.appendingPathComponent("cloud/issues.json"))
        // unreadable is taken as not there here, because these are error reports not yet sent: they are lost or
        // sent again
        items = Locked((file.read().takingUnreadableAsMissing ?? []).filter(IssueReport.fresh))
        self.cap = cap
    }

    /// The reports waiting (none older than 7 days).
    var pending: [IssueReport] { items.withLock { $0.filter(IssueReport.fresh) } }

    func add(_ r: IssueReport) {
        let snapshot = items.withLock { q -> [IssueReport] in
            q = q.filter(IssueReport.fresh)
            if q.contains(r) { return q }
            q.append(r)
            if q.count > cap { q.removeFirst(q.count - cap) }
            return q
        }
        file.write(snapshot)
    }

    func dropAll() {
        items.withLock { $0 = [] }
        file.delete()
    }

    func flush(send: (Data) async throws(CloudError) -> Void) async -> Int {
        let batch = pending
        var done = 0, sent = 0
        let enc = JSONEncoder()
        enc.outputFormatting = .sortedKeys
        for r in batch {
            guard let d = try? enc.encode(r) else { done += 1; continue }
            do throws(CloudError) {
                try await send(d)
                sent += 1
                done += 1
            } catch {
                if error.retryable { break }
                done += 1
            }
        }
        let snapshot = items.withLock { q -> [IssueReport] in
            q.removeAll { r in batch.prefix(done).contains(r) }
            return q
        }
        file.write(snapshot)
        return sent
    }

    /// Kind and code for an error; nil for errors that are not faults (cancellation and misuse).
    static func classify(_ e: RecognizerError) -> (kind: String, code: String)? {
        switch e {
        case .modelMissing: return ("model_load", "model_missing")
        case .checksumMismatch: return ("checksum_mismatch", "checksum_mismatch")
        case .signatureInvalid: return ("signature_invalid", "signature_invalid")
        case .manifestInvalid: return ("model_load", "manifest_invalid")
        case .modelIncompatible: return ("model_load", "model_incompatible")
        case .unsupportedAudioFormat: return ("audio_input", "unsupported_audio_format")
        case .neuralEngineUnavailable: return ("fallback", "ane_unavailable")
        case .engineFailed(let code, _): return ("engine_failed", "engine:\(code)")
        case .storageFailed: return ("other", "storage_failed")
        case .sessionActive, .sessionClosed, .cancelled, .serviceUnavailable,
             .offline, .serverRejected, .insufficientStorage, .updateDeferred,
             .contributionUnavailable, .microphoneUnavailable, .invalidArgument:
            return nil
        }
    }
}
