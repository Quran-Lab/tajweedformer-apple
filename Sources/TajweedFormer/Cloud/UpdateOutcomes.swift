import Foundation
import QuranLabCore

/// SDK 4.1.0: how a new build's trial ended, and what that costs. Only two things fail a build: the
/// Core's `QLC_E_FILE` or `QLC_E_MANIFEST` at the install, the open or the warm chunk on device forms this trial installed
/// itself, and a second process death of the build with the trial's sentinel set. Everything else is not now: no
/// report, never a failed download, and a hold of 6 hours when it came after the Core accepted the new build's lease
/// (none when it met a take, 44.7). A failed trial is reported once as the issue `update_failed`, code
/// `trial:<stage>:<code>`.
enum UpdateOutcomes {
    /// Where a trial ended (44.10 `stage`).
    enum Stage: String, Sendable, Codable, CaseIterable {
        case fetch, wait, lease, install, open, warm
    }

    enum Outcome: String, Sendable {
        case passed, failed
        case notNow = "not_now"
    }

    /// What ended a trial (44.10 `error`): a Core status with its detail, an HTTP answer (or none) with its error code,
    /// a platform's condition, or none (nothing ended it; or a condition the SDK found, its `errorCode`).
    struct End: Sendable, Equatable {
        enum Kind: String, Sendable {
            case core, http, platform, none
        }

        var kind: Kind
        var coreStatus: Int? = nil
        var coreDetail: Int? = nil
        var httpStatus: Int? = nil
        var errorCode: String? = nil
        var platform: String? = nil

        static let nothing = End(kind: .none)
        static func core(_ status: Int, detail: Int = 0) -> End { End(kind: .core, coreStatus: status, coreDetail: detail) }
        static func http(_ status: Int?, _ code: String?) -> End { End(kind: .http, httpStatus: status, errorCode: code) }
        static func platform(_ name: String) -> End { End(kind: .platform, platform: name) }
        static func condition(_ name: String) -> End { End(kind: .none, errorCode: name) }
        /// 44.7 item 0 (1.23.5): the app's own call ended the window or trial (no vector names it: never a hold).
        static let appCall = End.condition("app_call")
    }

    /// What a trial's end costs (44.10's expectation of a case).
    struct Decision: Sendable, Equatable {
        var outcome: Outcome
        /// The hold before the build is tried again, its lease included (44.6 item 2): 0 or `holdSeconds`.
        var holdSeconds: Int
        /// Failed only: one issue `update_failed` per build and install, its code `reportCode`.
        var report: Bool
        var reportCode: String?
        /// The host or security signal that still goes out (`model_redirected`, `checksum_mismatch`,
        /// `signature_invalid`), or nil.
        var signal: String?
    }

    /// 44.6 item 2: at least 6 hours.
    static let holdSeconds = 21_600
    /// 44.4, Failed item 1: the second death of a build with the sentinel set fails it.
    static let deathsToFail = 2
    /// 44.6 item 4: a lease asked of the server for a re-lease at an open, at most once per build in this time.
    static let reLeaseBoundSeconds: Int64 = 1_800
    /// 44.6 item 5: no lease requested for a build within this time of a good one for it.
    static let leaseFloorSeconds: Int64 = 1_800

    static func decide(_ stage: Stage, _ end: End, fresh: Bool, reLeased: Bool = false, afterLease: Bool, crashes: Int = 0) -> Decision {
        let o = outcome(stage, end, fresh: fresh, crashes: crashes)
        let failed = o == .failed
        return Decision(outcome: o, holdSeconds: hold(stage, end, afterLease: afterLease, outcome: o), report: failed,
                        reportCode: failed ? code(stage, end) : nil, signal: signal(stage, end))
    }

    /// 44.4: failed only for the new build's own files after a fresh install, or two deaths with the sentinel set;
    /// passed when nothing ended the trial; not now for everything else.
    static func outcome(_ stage: Stage, _ end: End, fresh: Bool, crashes: Int) -> Outcome {
        if end.kind == .platform, let p = end.platform, p == "crash" || p == "oom_kill" {
            return (stage == .open || stage == .warm) && crashes >= deathsToFail ? .failed : .notNow
        }
        if end.kind == .core, let s = end.coreStatus, s == Int(QLC_E_FILE) || s == Int(QLC_E_MANIFEST),
           stage == .install || stage == .open || stage == .warm, fresh {
            return .failed
        }
        if end.kind == .none, end.errorCode == nil { return .passed }
        return .notNow
    }

    /// 44.7: the trial ended waiting for a take, or at an install the Core refused as busy or that a take interrupted;
    /// 44.7 item 0 (1.23.5): or the app's own call ended it, at any stage.
    static func metATake(_ stage: Stage, _ end: End) -> Bool {
        if stage == .wait { return true }
        if end == .appCall { return true }
        guard stage == .install else { return false }
        if end.kind == .core { return end.coreStatus == Int(QLC_E_BUSY) }
        return end.kind == .none && (end.errorCode == "take_running" || end.errorCode == "take_started")
    }

    static func hold(_ stage: Stage, _ end: End, afterLease: Bool, outcome: Outcome) -> Int {
        outcome != .notNow || !afterLease || metATake(stage, end) ? 0 : holdSeconds
    }

    /// 44.4, Failed item 2: `trial:<stage>:<code>`, the code a Core status's name (`file`, `manifest`) with `:` and the
    /// detail when it is not 0, or the death (`crash`, `oom_kill`).
    static func code(_ stage: Stage, _ end: End) -> String {
        var c: String
        if end.kind == .platform {
            c = end.platform ?? "crash"
        } else {
            c = CoreFailure.statusName(end.coreStatus ?? 0) ?? "other"
            if let d = end.coreDetail, d != 0 { c += ":\(d)" }
        }
        return "trial:\(stage.rawValue):\(c)"
    }

    /// 44.4, Not now: the signal a host's answer on the fetch still sends (SPEC 15.4, 24.9), or nil.
    static func signal(_ stage: Stage, _ end: End) -> String? {
        guard stage == .fetch, end.kind == .http else { return nil }
        switch end.errorCode {
        case "redirect_followed": return "model_redirected"
        case "hash": return "checksum_mismatch"
        case "signature": return "signature_invalid"
        default: return nil
        }
    }

    /// 44.7 item 0 (1.23.5): the ends the app's own call causes when it asked the window to end: the model closed under the
    /// trial (`CoreStream.closed`), the window's not-now for it (`sessionActive`, `sessionClosed`), the Core busy with the
    /// app's model or holding the app's lease. Never the SDK's own cancellation (vector `open_cancelled`).
    static func appCallEnds(_ e: RecognizerError) -> Bool {
        if e == CoreStream.closed { return true }
        switch e {
        case .sessionActive, .sessionClosed: return true
        default: return CoreFailure.isBusy(e) || CoreFailure.isOtherBuildsLease(e)
        }
    }

    /// What the SDK's error says ended a trial at `stage`: the Core's status and detail when the Core refused a call
    /// (`CoreFailure.of`), else the platform's condition or the server's answer.
    static func end(of e: RecognizerError, at stage: Stage) -> End {
        // the model closed under the trial (the Client's close, the app's own open): CoreStream.closed is the Core's
        // engine status in form, so it is read first
        if e == CoreStream.closed { return .platform("closed_under_trial") }
        if let f = CoreFailure.of(e) { return .core(f.status, detail: f.detail) }
        switch e {
        case .cancelled:
            return .platform("cancelled")
        case .sessionActive, .sessionClosed:
            switch stage {
            case .install: return .condition("take_started")
            case .open, .warm: return .platform("closed_under_trial")
            default: return .condition("take_running")
            }
        case .insufficientStorage:
            return stage == .fetch || stage == .lease ? .condition("no_space") : .platform("quota")
        case .storageFailed(let why):
            return .platform(why.contains("key store") ? "keystore" : "io")
        case .offline(let why):
            if why.hasPrefix(Self.noRuntime) { return .condition("no_runtime") }
            return .http(nil, "network")
        case .serverRejected(let status, let code, _, _):
            return .http(status > 0 ? status : nil, code)
        case .checksumMismatch:
            return .http(200, "hash")
        case .signatureInvalid:
            return .http(200, "signature")
        default:
            return .condition("other")
        }
    }

    /// How the error of a trial with no runtime to open the build in begins (44.4: not now).
    static let noRuntime = "needs_connection: no Core runtime"
}

/// SDK 4.1.0 (44.4, 44.10): one trial of a new build as it goes: the stage it is at, whether the Core accepted the new
/// build's lease in it (`after_lease`), whether the device forms it opens are its own install's (`fresh_install`), and
/// whether its open's one re-lease was made (`re_leased`).
final class TrialRun: @unchecked Sendable {
    private let lock = NSLock()
    private var _stage: UpdateOutcomes.Stage
    private var _afterLease = false
    private var _fresh = false
    private var _reLeased = false
    private var _endedByAppCall = false

    init(stage: UpdateOutcomes.Stage = .wait, fresh: Bool = false) {
        _stage = stage
        _fresh = fresh
    }

    var stage: UpdateOutcomes.Stage {
        get { lock.lock(); defer { lock.unlock() }; return _stage }
        set { lock.lock(); _stage = newValue; lock.unlock() }
    }

    var afterLease: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _afterLease }
        set { lock.lock(); _afterLease = newValue; lock.unlock() }
    }

    var fresh: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _fresh }
        set { lock.lock(); _fresh = newValue; lock.unlock() }
    }

    var reLeased: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _reLeased }
        set { lock.lock(); _reLeased = newValue; lock.unlock() }
    }

    /// Contract 44.7 item 0 (1.23.5): the app's own call asked the window to end while the trial ran (its open, a warm
    /// or context change, a take's start).
    var endedByAppCall: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _endedByAppCall }
        set { lock.lock(); _endedByAppCall = newValue; lock.unlock() }
    }

    /// The trial's outcome: `error` nil when nothing ended it.
    func decide(_ error: RecognizerError?, crashes: Int = 0) -> UpdateOutcomes.Decision {
        let s = stage
        var end = error.map { UpdateOutcomes.end(of: $0, at: s) } ?? .nothing
        // 44.7 item 0 (1.23.5): what the app's own call caused (the model closed under the trial, the Core busy or holding
        // the app's lease, a take met) is not now with no hold; the SDK's own cancellation keeps its hold
        if let e = error, endedByAppCall, UpdateOutcomes.appCallEnds(e) { end = .appCall }
        return UpdateOutcomes.decide(s, end, fresh: fresh, reLeased: reLeased, afterLease: afterLease, crashes: crashes)
    }
}

/// SDK 4.1.0 (44.3): the builds whose device forms this process installed in a trial that has not ended (a trial's
/// install and its open may fall in two windows; its forms stay fresh until the trial ends, and never across a restart).
enum FreshForms {
    private static let builds = Locked<Set<String>>([])

    static func installed(_ build: String) { builds.withLock { _ = $0.insert(build) } }
    static func contains(_ build: String) -> Bool { builds.withLock { $0.contains(build) } }
    static func ended(_ build: String) { builds.withLock { _ = $0.remove(build) } }
}
