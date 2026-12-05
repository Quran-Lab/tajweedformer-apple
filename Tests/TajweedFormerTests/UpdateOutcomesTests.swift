import Foundation
import QuranLabCore
import XCTest
@testable import TajweedFormer

/// SDK 4.1.0, contract section 44.4 (`UPDATE_41.md`, contract release 4.1.0, 1.23.6): which failures of a new build's
/// trial are the build's (failed), which are passing (not now), and what each costs. `update_outcomes_44.json` (a byte
/// copy) fed case by case to the SDK's classifier (`UpdateOutcomes.decide`), comparing the outcome, the hold, the report
/// and its code, and the signal; the SDK's errors read back to the Core's status and detail the classifier needs.
final class UpdateOutcomesTests: XCTestCase {
    static func end(_ e: [String: Any]) throws -> UpdateOutcomes.End {
        let kind = try XCTUnwrap(UpdateOutcomes.End.Kind(rawValue: try XCTUnwrap(e["kind"] as? String)))
        return UpdateOutcomes.End(kind: kind, coreStatus: e["core_status"] as? Int, coreDetail: e["core_detail"] as? Int,
                                  httpStatus: e["http_status"] as? Int, errorCode: e["error_code"] as? String, platform: e["platform"] as? String)
    }

    func testTheContractVectorsReplayed() throws {
        let v = try V40.json("update_outcomes_44.json")
        XCTAssertEqual(v["format"] as? String, "quranlab.update-outcomes-44/1")
        // the Core's numbers the vectors were made with are the ones this SDK is built against
        let core = try XCTUnwrap(v["core"] as? [String: Any])
        let statuses = try XCTUnwrap(core["statuses"] as? [String: Int])
        let mine: [String: Int] = ["QLC_OK": 0, "QLC_E_ARG": QLC_E_ARG, "QLC_E_NOMEM": QLC_E_NOMEM, "QLC_E_STORAGE": QLC_E_STORAGE,
                                   "QLC_E_MANIFEST": QLC_E_MANIFEST, "QLC_E_NEEDS_CONNECTION": QLC_E_NEEDS_CONNECTION, "QLC_E_LEASE": QLC_E_LEASE,
                                   "QLC_E_FILE": QLC_E_FILE, "QLC_E_ENGINE": QLC_E_ENGINE, "QLC_E_STOPPED": QLC_E_STOPPED,
                                   "QLC_E_KEYSTORE": QLC_E_KEYSTORE, "QLC_E_BUSY": QLC_E_BUSY]
        XCTAssertEqual(statuses, mine)
        let lease = try XCTUnwrap(core["lease_details"] as? [String: Int])
        XCTAssertEqual(lease["QLC_D_LEASE_BUILD"], QLC_D_LEASE_BUILD)
        XCTAssertEqual(lease["QLC_D_LEASE_KEY_ID"], QLC_D_LEASE_KEY_ID)
        XCTAssertEqual(lease["QLC_D_LEASE_MODEL"], QLC_D_LEASE_MODEL)
        XCTAssertEqual(lease["QLC_D_LEASE_EXPIRED"], QLC_D_LEASE_EXPIRED)
        let file = try XCTUnwrap(core["file_details"] as? [String: Int])
        XCTAssertEqual(file["QLC_D_FILE_TAG"], QLC_D_FILE_TAG)
        XCTAssertEqual(file["QLC_D_FILE_PLAIN_SHA256"], QLC_D_FILE_PLAIN_SHA256)
        let constants = try XCTUnwrap(v["constants"] as? [String: Any])
        XCTAssertEqual(constants["hold_s"] as? Int, UpdateOutcomes.holdSeconds)
        XCTAssertEqual(constants["deaths_to_fail"] as? Int, UpdateOutcomes.deathsToFail)
        XCTAssertEqual((constants["re_lease_bound_s"] as? Int).map(Int64.init), UpdateOutcomes.reLeaseBoundSeconds)
        XCTAssertEqual((constants["lease_floor_s"] as? Int).map(Int64.init), UpdateOutcomes.leaseFloorSeconds)
        XCTAssertEqual(constants["report_kind"] as? String, "update_failed")
        XCTAssertEqual(v["stages"] as? [String], UpdateOutcomes.Stage.allCases.map(\.rawValue))

        let cases = try XCTUnwrap(v["cases"] as? [[String: Any]])
        let counts = try XCTUnwrap(v["counts"] as? [String: Int])
        var read = 0
        var outcomes: [String: Int] = [:]
        for c in cases {
            let name = c["name"] as? String ?? "?"
            let stage = try XCTUnwrap(UpdateOutcomes.Stage(rawValue: try XCTUnwrap(c["stage"] as? String)), name)
            let e = try Self.end(try XCTUnwrap(c["error"] as? [String: Any], name))
            let got = UpdateOutcomes.decide(stage, e, fresh: try XCTUnwrap(c["fresh_install"] as? Bool, name),
                                            reLeased: try XCTUnwrap(c["re_leased"] as? Bool, name),
                                            afterLease: try XCTUnwrap(c["after_lease"] as? Bool, name),
                                            crashes: try XCTUnwrap(c["crashes_with_sentinel"] as? Int, name))
            XCTAssertEqual(got.outcome.rawValue, c["expected"] as? String, name)
            XCTAssertEqual(got.holdSeconds, c["hold_s"] as? Int, name)
            XCTAssertEqual(got.report, c["report"] as? Bool, name)
            XCTAssertEqual(got.reportCode, c["report_code"] as? String, name)
            XCTAssertEqual(got.signal, c["signal"] as? String, name)
            outcomes[got.outcome.rawValue, default: 0] += 1
            read += 1
        }
        XCTAssertEqual(read, counts["cases"], "every case of the file is read")
        XCTAssertEqual(read, 71)
        XCTAssertEqual(outcomes, ["passed": 2, "failed": 8, "not_now": 61])
    }

    /// The SDK's error of every Core refusal reads back to its status and detail (`CoreFailure.of`), so the classifier
    /// sees what the Core said; an error that is no Core refusal reads as none.
    func testTheCoresStatusIsReadBackFromItsError() {
        let calls = ["qlc_install", "qlc_model_open"]
        var pairs: [(Int, Int)] = [(QLC_E_NOMEM, 0), (QLC_E_STORAGE, 3), (QLC_E_MANIFEST, 0), (QLC_E_MANIFEST, 2), (QLC_E_NEEDS_CONNECTION, 0),
                                   (QLC_E_FILE, QLC_D_FILE_TAG), (QLC_E_FILE, QLC_D_FILE_PLAIN_SHA256), (QLC_E_FILE, 1), (QLC_E_ENGINE, 0),
                                   (QLC_E_STOPPED, 0), (QLC_E_KEYSTORE, 0), (QLC_E_BUSY, 0), (QLC_E_ARG, 0)]
        for d in [QLC_D_LEASE_SIGNATURE, QLC_D_LEASE_BUILD, QLC_D_LEASE_KEY_ID, QLC_D_LEASE_MODEL, QLC_D_LEASE_EXPIRED, QLC_D_LEASE_NO_ACCEL] {
            pairs.append((QLC_E_LEASE, d))
        }
        for call in calls {
            for (s, d) in pairs {
                let back = CoreFailure.of(CoreFailure(status: s, detail: d, call: call).recognizerError)
                XCTAssertEqual(back?.status, s, "\(s) \(d) \(call)")
                // the errors that keep no detail read as 0
                let kept = [QLC_E_NEEDS_CONNECTION, QLC_E_STOPPED, QLC_E_KEYSTORE, QLC_E_BUSY, QLC_E_NOMEM].contains(s) ? 0 : d
                XCTAssertEqual(back?.detail, kept, "\(s) \(d) \(call)")
            }
        }
        for e: RecognizerError in [.checksumMismatch(file: "tokens.txt"), .manifestInvalid("files missing"), .offline("no network"),
                                   .storageFailed("cannot place the model"), .sessionActive, .cancelled, .signatureInvalid] {
            XCTAssertNil(CoreFailure.of(e), "\(e)")
        }
    }

    /// The trial's errors as the classifier reads them, at the stage where they ended it.
    func testATrialsErrorsAsTheClassifierReadsThem() {
        typealias U = UpdateOutcomes
        let file14 = CoreFailure(status: QLC_E_FILE, detail: QLC_D_FILE_TAG, call: "qlc_model_open").recognizerError
        XCTAssertEqual(U.end(of: file14, at: .open), .core(QLC_E_FILE, detail: QLC_D_FILE_TAG))
        let fresh = TrialRun(stage: .open, fresh: true)
        fresh.afterLease = true
        let d = fresh.decide(file14)
        XCTAssertEqual(d.outcome, .failed)
        XCTAssertEqual(d.reportCode, "trial:open:file:14")
        let stale = TrialRun(stage: .open, fresh: false)
        stale.afterLease = true
        XCTAssertEqual(stale.decide(file14), U.Decision(outcome: .notNow, holdSeconds: 21_600, report: false, reportCode: nil, signal: nil))
        XCTAssertEqual(U.end(of: CoreStream.closed, at: .warm), .platform("closed_under_trial"))
        XCTAssertEqual(U.end(of: .sessionActive, at: .wait), .condition("take_running"))
        XCTAssertEqual(U.end(of: .sessionActive, at: .install), .condition("take_started"))
        XCTAssertEqual(U.end(of: .cancelled, at: .open), .platform("cancelled"))
        XCTAssertEqual(U.end(of: .offline("\(U.noRuntime) to try the build"), at: .open), .condition("no_runtime"))
        XCTAssertEqual(U.end(of: .serverRejected(status: 404, code: "build_unknown", message: ""), at: .lease), .http(404, "build_unknown"))
        XCTAssertEqual(U.end(of: .checksumMismatch(file: "model.qlm"), at: .fetch), .http(200, "hash"))
        XCTAssertEqual(U.decide(.fetch, U.end(of: .checksumMismatch(file: "model.qlm"), at: .fetch), fresh: false, afterLease: false).signal,
                       "checksum_mismatch")
        // a take met at the install holds nothing, not even after the lease
        let take = TrialRun(stage: .install, fresh: true)
        take.afterLease = true
        XCTAssertEqual(take.decide(.sessionActive).holdSeconds, 0)
        XCTAssertEqual(take.decide(CoreFailure(status: QLC_E_BUSY, detail: 0, call: "qlc_install").recognizerError).holdSeconds, 0)
        XCTAssertEqual(take.decide(CoreFailure(status: QLC_E_NOMEM, detail: 0, call: "qlc_install").recognizerError).holdSeconds, 21_600)
        XCTAssertEqual(take.decide(nil).outcome, .passed)
    }

    /// 44.7 item 3: an app's call waits at most 10 seconds for a take (the bound 18.4.7.1 puts on an open's wait), then goes
    /// on without the install (30 s to the 4.1.0 contract); the SDK's own calls wait for the take's end.
    func testAnAppsCallWaitsTenSecondsForATake() {
        XCTAssertEqual(ModelUpdater.appTakeWait, 10)
    }

    /// 44.6 item 4: another build's lease at an open is the Core's `QLC_E_LEASE` with detail 5, 6 or 7 (the 4.1.0 Core's
    /// open says 6 or 7, its accept 5); any other lease refusal is not (before the 4.1.0 contract only detail 6 was taken so).
    func testAnotherBuildsLeaseIsDetailFiveSixOrSeven() {
        for d in [QLC_D_LEASE_BUILD, QLC_D_LEASE_KEY_ID, QLC_D_LEASE_MODEL] {
            XCTAssertTrue(CoreFailure.isOtherBuildsLease(CoreFailure(status: QLC_E_LEASE, detail: d, call: "qlc_model_open").recognizerError), "\(d)")
        }
        for d in [QLC_D_LEASE_SIGNATURE, QLC_D_LEASE_INSTALL, QLC_D_LEASE_EXPIRED, QLC_D_LEASE_NO_ACCEL] {
            XCTAssertFalse(CoreFailure.isOtherBuildsLease(CoreFailure(status: QLC_E_LEASE, detail: d, call: "qlc_model_open").recognizerError), "\(d)")
        }
        XCTAssertFalse(CoreFailure.isOtherBuildsLease(CoreFailure(status: QLC_E_FILE, detail: QLC_D_LEASE_KEY_ID, call: "qlc_model_open").recognizerError))
    }
}
