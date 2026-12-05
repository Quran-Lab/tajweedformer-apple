import Foundation
import XCTest
@testable import TajweedFormer

/// SDK 4.1.0, ANALYTICS_40.md 22.7: how often each ayah was recited. Each measured take adds 1 to each ayah of its range,
/// in the step and the write that add it to `ayahs` and `surah_ayahs`, per UTC day; never from `reportRecited`. A body
/// carries at most 2,000 keys (`ayah_counts_dropped` says how many ayahs that left out) and at most 65,536 bytes.
/// `per_ayah_40.json` (the contract's, a byte copy) replayed case by case.
final class PerAyahTests: XCTestCase {
    static let fields = ["ayahs", "surah_ayahs", "app_ayahs", "app_surah_ayahs", "ayah_counts", "ayah_counts_dropped"]

    static func store(_ storage: URL = Fixtures.storage(), enabled: Bool = true, clock: @escaping @Sendable () -> Date) -> AnalyticsStore {
        AnalyticsStore(storage: storage, enabled: enabled,
                       context: .init(platform: "ios", sdkVersion: SDKInfo.version, appVersion: "2.1", deviceClass: "A17", soc: "a17",
                                      osMajor: 18, ramTier: "8_16"),
                       clock: clock)
    }

    /// Noon UTC of a `yyyy-MM-dd` day.
    static func noon(_ day: String) throws -> Date { try XCTUnwrap(DayMath.date(day)).addingTimeInterval(12 * 3600) }

    /// The recited fields of a sealed body, as the vectors write them (every map's values as Int).
    static func recited(_ body: [String: Any]) -> [String: AnyHashable] {
        var out: [String: AnyHashable] = [:]
        for f in fields {
            if let n = body[f] as? Int { out[f] = n }
            if let m = body[f] as? [String: Int] { out[f] = m }
        }
        return out
    }

    func testTheContractVectorsReplayed() throws {
        let v = try V40.json("per_ayah_40.json")
        XCTAssertEqual(v["recited_fields"] as? [String], Self.fields)
        let limits = try XCTUnwrap(v["limits"] as? [String: Int])
        XCTAssertEqual(limits["max_keys"], AyahCounts.maxKeys)
        XCTAssertEqual(limits["count_max"], AyahCounts.countMax)
        XCTAssertEqual(limits["body_max_bytes"], AyahCounts.bodyMax)
        let cases = try XCTUnwrap(v["cases"] as? [[String: Any]])
        XCTAssertEqual(cases.count, 18)
        for c in cases {
            let name = c["name"] as? String ?? "?"
            let flags = c["flags"] as? [String: Any] ?? [:]
            let now = Locked(Date(timeIntervalSince1970: 0))
            let a = Self.store(enabled: flags["analytics"] as? Bool != false, clock: { now.withLock { $0 } })
            // flags.metrics: the groups it names off (none of them touches these fields)
            a.metricsOff.withLock { $0 = Set(((flags["metrics"] as? [String: Bool]) ?? [:]).filter { !$0.value }.keys) }
            let detector = flags["recited"] as? Bool != false
            var began = Set<Int>()
            var bodies: [[String: Any]?] = []
            for e in try XCTUnwrap(c["events"] as? [[String: Any]]) {
                let day = try XCTUnwrap(e["day"] as? String)
                now.withLock { $0 = try! Self.noon(day) }
                if e["event"] as? String == "seal" {
                    let before = a.sealed.count
                    a.seal(only: [day])
                    let newest = a.sealed.max { $0.seq < $1.seq }
                    bodies.append(a.sealed.count > before ? newest.map { TelemetryDeltaTests.json($0.body) } : nil)
                    continue
                }
                let id = try XCTUnwrap(e["id"] as? Int)
                let report = (e["report"] as? [String: Int]).map {
                    SessionShared.Recited(surah: $0["surah"] ?? 0, ayahFrom: $0["from"] ?? 0, ayahTo: $0["to"] ?? 0)
                }
                guard detector else {
                    // the detector did not run: the take has no journal entry and no range, only the app's report
                    a.count(take: nil, measured: nil, report: report, late: false)
                    continue
                }
                // the detector ran: the take opened in the journal once (17.6), then is counted by its id
                if began.insert(id).inserted { a.recitedBegan(UInt64(id)) }
                let measured: CoreRecited? = (e["found"] as? Bool) == true
                    ? CoreRecited(surah: e["surah"] as? Int ?? 0, first: e["first"] as? Int ?? 0, last: e["last"] as? Int ?? 0, score: 9,
                                  context: e["context"] as? Bool ?? false, ties: e["ties"] as? Int ?? 0)
                    : nil
                a.count(take: UInt64(id), measured: measured, report: report, late: false)
            }
            let expect = try XCTUnwrap(c["expect"] as? [Any])
            XCTAssertEqual(bodies.count, expect.count, name)
            for (i, (body, want)) in zip(bodies, expect).enumerated() {
                let got = body.map(Self.recited) ?? [:]
                if let want = want as? [String: Any] {
                    XCTAssertEqual(got, Self.recited(want), "\(name), delta \(i)")
                    // 22.7.2 item 7: the values add up to `ayahs`, less the dropped ayahs' counts (each at least 1)
                    let counts = (body?["ayah_counts"] as? [String: Int]) ?? [:]
                    let sum = counts.values.reduce(0, +), ayahs = body?["ayahs"] as? Int ?? 0
                    if let dropped = body?["ayah_counts_dropped"] as? Int {
                        XCTAssertLessThanOrEqual(sum + dropped, ayahs, name)
                        XCTAssertEqual(counts.count, AyahCounts.maxKeys, name)
                    } else {
                        XCTAssertEqual(sum, ayahs, name)
                    }
                    for (s, n) in (body?["surah_ayahs"] as? [String: Int]) ?? [:] {
                        XCTAssertLessThanOrEqual(counts.filter { $0.key.hasPrefix(s + ":") }.values.reduce(0, +), n, name)
                    }
                    // measured: never in `reported`
                    let reported = (body?["reported"] as? [String]) ?? []
                    XCTAssertFalse(reported.contains("ayah_counts") || reported.contains("ayah_counts_dropped"), name)
                } else {
                    XCTAssertTrue(got.isEmpty, "\(name), delta \(i): nothing of the recited fields to send, got \(got)")
                }
            }
        }
    }

    /// The SDK never writes a key or a value the server refuses (22.7.4 item 1, the vector's `server.refused`): keys that
    /// are no Hafs ayah, a count of 0, and the count is capped at 10,000,000.
    func testTheWireCarriesOnlyWhatTheServerTakes() throws {
        let v = try V40.json("per_ayah_40.json")
        let server = try XCTUnwrap(v["server"] as? [String: Any])
        XCTAssertEqual((server["refused"] as? [Any])?.count, 15)
        let w = AyahCounts.wire(["2:287": 1, "115:1": 1, "1:0": 1, "0:1": 1, "01:1": 1, "1": 1, "1: 1": 1, "1:1": 0, "114:6": 12_000_000, "2:255": 4])
        XCTAssertEqual(w.counts, ["114:6": 10_000_000, "2:255": 4])
        XCTAssertEqual(w.dropped, 0, "a key that is no ayah is never counted, not dropped")
        let key = try NSRegularExpression(pattern: "^[1-9][0-9]{0,2}:[1-9][0-9]{0,2}$")
        var all: [String: Int] = [:]
        for s in 1...114 { for a in 1...QuranIndex.ayahs[s - 1] { all[AyahCounts.key(s, a)] = a } }
        XCTAssertEqual(all.count, 6236)
        let full = AyahCounts.wire(all)
        XCTAssertEqual(full.counts.count, 2000)
        XCTAssertEqual(full.dropped, 4236, "1 to 6,236: keys, not their counts")
        for (k, n) in full.counts {
            XCTAssertNotNil(key.firstMatch(in: k, range: NSRange(k.startIndex..., in: k)), k)
            XCTAssertTrue((1...AyahCounts.countMax).contains(n), k)
        }
        // equal counts: the earlier ayah in mushaf order is kept
        let tie = AyahCounts.wire(["3:1": 1, "2:2": 1, "2:1": 1], keep: 2)
        XCTAssertEqual(tie.counts, ["2:1": 1, "2:2": 1])
        XCTAssertEqual(tie.dropped, 1)
    }

    /// 22.7.3 item 3: a body that would be over its bytes drops more of the smallest counts (the same rule) until it fits;
    /// the values plus the dropped ayahs stay within `ayahs`.
    func testABodyOverItsBytesDropsMoreOfTheSmallestCounts() throws {
        let a = Self.store(clock: { Date(timeIntervalSince1970: 1_790_000_000) })
        for (i, s) in (2...9).enumerated() {
            a.recitedBegan(UInt64(i + 1))
            a.count(take: UInt64(i + 1), measured: CoreRecited(surah: s, first: 1, last: QuranIndex.ayahs[s - 1], score: 9), report: nil, late: false)
        }
        a.recitedBegan(100)
        a.count(take: 100, measured: CoreRecited(surah: 2, first: 255, last: 257, score: 9), report: nil, late: false)
        a.bodyLimit.withLock { $0 = 12_000 }
        a.seal()
        let sealed = try XCTUnwrap(a.sealed.last)
        XCTAssertLessThanOrEqual(sealed.body.count, 12_000)
        let body = TelemetryDeltaTests.json(sealed.body)
        let counts = try XCTUnwrap(body["ayah_counts"] as? [String: Int])
        let dropped = try XCTUnwrap(body["ayah_counts_dropped"] as? Int)
        let total = (2...9).map { QuranIndex.ayahs[$0 - 1] }.reduce(0, +)
        XCTAssertEqual(counts.count + dropped, total, "every counted ayah is kept or dropped")
        XCTAssertEqual(counts["2:255"], 2, "the largest counts are kept")
        XCTAssertLessThanOrEqual(counts.values.reduce(0, +) + dropped, body["ayahs"] as? Int ?? 0)
    }

    /// A take is counted into its own UTC day (22.7.2 item 1), the day it began, also when its search
    /// runs later (after midnight, or when a timer fires on a resume days later).
    func testADeferredSearchCountsIntoItsTakesDay() throws {
        let now = Locked(try Self.noon("2026-12-03"))
        let a = Self.store(clock: { now.withLock { $0 } })
        a.recitedBegan(1)
        now.withLock { $0 = try! Self.noon("2026-12-04") }
        a.count(take: 1, measured: CoreRecited(surah: 1, first: 1, last: 7, score: 9), report: nil, late: false)
        let days = a.pending
        XCTAssertEqual(days.first { $0.day == "2026-12-03" }?.ayahs, 7, "\(days.map(\.day))")
        XCTAssertNil(days.first { $0.day == "2026-12-04" }?.ayahCounts)
    }

    /// The counts live with the day's other counters: a restart keeps a day not sealed yet, and the app's report of a
    /// take the detector counted nothing for never adds a key.
    func testTheCountsSurviveARestartAndTheAppsReportAddsNone() throws {
        let storage = Fixtures.storage()
        let clock: @Sendable () -> Date = { Date(timeIntervalSince1970: 1_790_000_000) }
        var a: AnalyticsStore? = Self.store(storage, clock: clock)
        a?.recitedBegan(1)
        a?.count(take: 1, measured: CoreRecited(surah: 112, first: 1, last: 4, score: 9), report: nil, late: false)
        a?.count(take: nil, measured: nil, report: SessionShared.Recited(surah: 113, ayahFrom: 1, ayahTo: 5), late: true)
        a?.reportRecited(surah: 114, ayahFrom: 1, ayahTo: 6)
        a?.saveNow()
        a = nil
        let b = Self.store(storage, clock: clock)
        let d = try XCTUnwrap(b.pending.first)
        XCTAssertEqual(d.ayahCounts, ["112:1": 1, "112:2": 1, "112:3": 1, "112:4": 1])
        b.seal()
        let body = TelemetryDeltaTests.json(try XCTUnwrap(b.sealed.last).body)
        XCTAssertEqual(body["ayah_counts"] as? [String: Int], ["112:1": 1, "112:2": 1, "112:3": 1, "112:4": 1])
        XCTAssertNil(body["ayah_counts_dropped"])
        XCTAssertEqual(body["app_ayahs"] as? Int, 11)
    }
}
