import Foundation
import XCTest
@testable import TajweedFormer

/// SDK 4.1.0: one ayah search per take (`RecitedDecision`). The app's report made during the take, within the window
/// after it, or before the next take starts decides the take: its range counts and the Core's search never runs for it,
/// and the take closes in the journal without a search (a blank take in its place, so a start's recovery never searches
/// it). With no report by then the search runs once and its range counts. A cancelled take, or one without audio, closes
/// without a search and counts nothing.
final class RecitedDecisionTests: XCTestCase {
    /// What the decision did, in order.
    final class Log: @unchecked Sendable {
        let calls = Locked<[String]>([])
        let counted = Locked<[(CoreRecited?, SessionShared.Recited?)]>([])
        func add(_ s: String) { calls.withLock { $0.append(s) } }
    }

    static let found = CoreRecited(surah: 36, first: 1, last: 12, score: 9)
    static let report = SessionShared.Recited(surah: 67, ayahFrom: 1, ayahTo: 5)

    func decision(_ log: Log, take: UInt64 = 7, range: CoreRecited? = found) -> RecitedDecision {
        RecitedDecision(take: take,
                        search: { log.add("search"); return range },
                        close: { log.add("close \(RecitedDecision.blank(take))") },
                        count: { (m: CoreRecited?, r: SessionShared.Recited?) in log.add("count"); log.counted.withLock { $0.append((m, r)) } },
                        dropped: { log.add("dropped") })
    }

    override func tearDown() async throws {
        await RecitedDecision.settle()
        RecitedDecision.window.withLock { $0 = 30 }
    }

    func waitUntil(_ what: String, timeout: TimeInterval = 10, _ done: () async -> Bool) async throws {
        let start = Date()
        while Date().timeIntervalSince(start) < timeout {
            if await done() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("timed out waiting for \(what)")
    }

    func testAReportDuringTheTakeIsCountedAndTheSearchNeverRuns() async {
        let log = Log()
        let d = decision(log)
        XCTAssertTrue(d.report(Self.report))
        d.awaitReported()
        XCTAssertEqual(log.calls.withLock { $0 }, ["count", "close \(RecitedDecision.blank(7))"])
        let c = log.counted.withLock { $0 }
        XCTAssertNil(c.first?.0, "no measured range")
        XCTAssertEqual(c.first?.1, Self.report)
        // decided: neither the window's end nor the next take searches it, and a second report counts nothing
        d.expire()
        await RecitedDecision.settle()
        XCTAssertFalse(d.report(Self.report))
        XCTAssertEqual(log.calls.withLock { $0 }.filter { $0 == "search" }, [])
        XCTAssertNotEqual(RecitedDecision.blank(7), 7)
    }

    func testAReportWithinTheWindowWins() async throws {
        RecitedDecision.window.withLock { $0 = 5 }
        let log = Log()
        let d = decision(log)
        d.awaitReport()
        XCTAssertTrue(RecitedDecision.pending === d)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(d.report(Self.report), "within the window: the app's range")
        await RecitedDecision.settle()
        XCTAssertNil(RecitedDecision.pending)
        XCTAssertEqual(log.calls.withLock { $0 }, ["count", "close \(RecitedDecision.blank(7))"])
    }

    func testWithNoReportTheSearchRunsOnceAtTheWindowsEnd() async throws {
        RecitedDecision.window.withLock { $0 = 0.2 }
        let log = Log()
        let d = decision(log)
        d.awaitReport()
        try await waitUntil("the search") { d.isDecided }
        XCTAssertEqual(log.calls.withLock { $0 }, ["search", "count"])
        XCTAssertEqual(log.counted.withLock { $0 }.first?.0, Self.found)
        XCTAssertNil(log.counted.withLock { $0 }.first?.1)
        XCTAssertEqual(d.range, Self.found, "a later report's outcomes are paired with it")
        XCTAssertFalse(d.report(Self.report), "too late: the take was counted from the search")
    }

    func testTheNextTakeDecidesTheTakeBeforeIt() async throws {
        RecitedDecision.window.withLock { $0 = 60 }
        let log = Log()
        let first = decision(log, take: 1)
        first.awaitReport()
        // the next take's start (`TajweedRecognizer.startTake`)
        await RecitedDecision.settle()
        XCTAssertTrue(first.isDecided)
        XCTAssertEqual(log.calls.withLock { $0 }, ["search", "count"])
        // a decision that waits ends when the next one starts to wait
        let second = decision(log, take: 2), third = decision(log, take: 3)
        second.awaitReport()
        third.awaitReport()
        try await waitUntil("the earlier decision") { second.isDecided }
        XCTAssertFalse(third.isDecided)
        XCTAssertTrue(RecitedDecision.pending === third)
    }

    func testACancelledTakeClosesWithoutASearch() {
        let log = Log()
        let d = decision(log)
        d.drop()
        XCTAssertEqual(log.calls.withLock { $0 }, ["dropped", "close \(RecitedDecision.blank(7))"])
        d.expire()
        XCTAssertFalse(d.report(Self.report))
        XCTAssertEqual(log.counted.withLock { $0 }.count, 0)
    }

    /// The Session's side (`TajweedSession.countAfterEnd`): a report after the take ended goes to its decision while the
    /// search has not run; after it, only to the late count (the decision is not decided twice).
    func testAReportAfterTheTakesEndGoesToItsDecision() async throws {
        RecitedDecision.window.withLock { $0 = 60 }
        let log = Log()
        let shared = SessionShared(backend: .cpu)
        let d = decision(log)
        shared.setDecision(d)
        XCTAssertNil(shared.takeEnded(counts: true), "no report during the take")
        d.awaitReport()
        let r = try XCTUnwrap(shared.report(Self.report))
        TajweedSession.countAfterEnd(r, shared: shared)
        d.awaitReported()
        XCTAssertEqual(log.calls.withLock { $0 }, ["count", "close \(RecitedDecision.blank(7))"])
        XCTAssertNil(shared.measured)
        XCTAssertNil(shared.report(Self.report), "one report per take")
        // after the search: the late count, paired with the measured range
        let log2 = Log()
        let shared2 = SessionShared(backend: .cpu)
        let d2 = decision(log2, take: 8)
        shared2.setDecision(d2)
        _ = shared2.takeEnded(counts: true)
        d2.awaitReport()
        await RecitedDecision.settle()
        XCTAssertEqual(shared2.measured, Self.found)
        let r2 = try XCTUnwrap(shared2.report(Self.report))
        TajweedSession.countAfterEnd(r2, shared: shared2)
        XCTAssertEqual(log2.calls.withLock { $0 }, ["search", "count"], "the decision counted once, from the search")
    }

    /// A report made during the take (counted at its end) is waited for by the next take's start, so its blank take
    /// never lands after the next take's begin in the journal.
    func testAReportAtTheTakesEndIsWaitedForByTheNextTake() async {
        let log = Log()
        let d = RecitedDecision(take: 7, search: { log.add("search"); return nil },
                                close: { Thread.sleep(forTimeInterval: 0.3); log.add("close") },
                                count: { (_: CoreRecited?, _: SessionShared.Recited?) in log.add("count") }, dropped: { log.add("dropped") })
        XCTAssertTrue(d.report(Self.report))
        await RecitedDecision.settle()
        XCTAssertTrue(log.calls.withLock { $0 }.contains("close"), "the next take begins after the blank take")
    }

    /// A late report never waits for a search that runs (the search holds the Core's call lock, which an install or an
    /// open holds for seconds; `reportRecited` is often on the main thread).
    func testALateReportNeverWaitsForTheSearch() async throws {
        let log = Log()
        let d = RecitedDecision(take: 7, search: { Thread.sleep(forTimeInterval: 1); log.add("search"); return Self.found },
                                close: { log.add("close") },
                                count: { (_: CoreRecited?, _: SessionShared.Recited?) in log.add("count") }, dropped: { log.add("dropped") })
        Thread.detachNewThread { d.expire() }
        try await Task.sleep(nanoseconds: 150_000_000)
        let t0 = Date()
        _ = d.report(Self.report)
        XCTAssertLessThan(Date().timeIntervalSince(t0), 0.3, "the report's caller is not held")
        try await waitUntil("the search") { d.isDecided && log.calls.withLock { $0 }.contains("search") }
    }

    /// A report that comes while the search runs is counted once the search ends, as a late report paired with its
    /// range (17.9), and the decision is counted once from the search.
    func testAReportDuringTheSearchIsCountedAfterIt() async throws {
        let log = Log()
        let lates = Locked<[(CoreRecited?, SessionShared.Recited)]>([])
        let d = RecitedDecision(take: 7, search: { Thread.sleep(forTimeInterval: 0.5); log.add("search"); return Self.found },
                                close: { log.add("close") },
                                count: { (_: CoreRecited?, _: SessionShared.Recited?) in log.add("count") }, dropped: { log.add("dropped") },
                                late: { (m: CoreRecited?, r: SessionShared.Recited) in lates.withLock { $0.append((m, r)) } })
        Thread.detachNewThread { d.expire() }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(d.report(Self.report), "kept for after the search")
        d.awaitReported()
        XCTAssertEqual(log.calls.withLock { $0 }, ["search", "count"])
        XCTAssertEqual(lates.withLock { $0 }.map(\.0), [Self.found])
        XCTAssertEqual(lates.withLock { $0 }.map(\.1), [Self.report])
        XCTAssertFalse(d.report(Self.report), "after the search: the caller counts it late")
    }

    /// No take's end and no live swap run the search any more: only `RecitedDecision.expire` calls `recitedFinish` in
    /// the recognizer (the start's recovery of a killed process's takes is `ProtectedRuntime.prepareRecited`'s).
    func testOnlyTheDecisionSearchesATake() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/TajweedFormer")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: sources.path), "the sources are not on this device")
        let recognizer = try String(contentsOf: sources.appendingPathComponent("Tajweed/TajweedRecognizer.swift"), encoding: .utf8)
        XCTAssertNil(recognizer.range(of: "recitedFinish("), "the recognizer never searches a take itself")
        let decision = try String(contentsOf: sources.appendingPathComponent("Tajweed/RecitedDecision.swift"), encoding: .utf8)
        XCTAssertNotNil(decision.range(of: "recitedFinish("))
    }

    /// ANALYTICS_40 22.8 item 2: the report is persisted with the take (counted from the app's range, the take no longer
    /// pending) before the Core's take closes blank, so a kill in between never loses it (to 22.8 the close came first).
    func testAReportIsPersistedBeforeTheBlankClose() {
        let log = Log()
        let d = decision(log)
        XCTAssertTrue(d.report(Self.report))
        d.awaitReported()
        XCTAssertEqual(log.calls.withLock { $0 }, ["count", "close \(RecitedDecision.blank(7))"])
    }

    /// 22.8 item 1: the Client's close ends the window of the take that waits for its report: with none it is searched
    /// once, at the close.
    func testTheClientsCloseEndsTheWindow() async throws {
        RecitedDecision.window.withLock { $0 = 600 }
        let log = Log()
        let d = decision(log)
        d.awaitReport()
        RecitedDecision.clientClosed()
        try await waitUntil("the search at the close") { d.isDecided }
        XCTAssertEqual(log.calls.withLock { $0 }, ["search", "count"])
    }

    /// 22.8 item 4: the recovery at a start searches only a take with no report and no blank close: a pending take (no
    /// report) is counted from its stored result or searched once; the open take that is not pending is a reported take
    /// whose blank close did not happen (closed blank, never searched) or the SDK's own blank take (left as it is).
    func testTheRecoverySearchesOnlyATakeWithNoReportAndNoBlankClose() {
        typealias D = RecitedDecision
        let stored = Self.found
        XCTAssertEqual(D.recoveryPlan(pending: [7], open: 7, done: [:], blanks: []), [.search(7)], "killed during a take with no report: one search")
        XCTAssertEqual(D.recoveryPlan(pending: [7], open: nil, done: [7: stored], blanks: []), [.stored(7, stored)], "finished already: its stored result")
        XCTAssertEqual(D.recoveryPlan(pending: [], open: 7, done: [:], blanks: []), [.closeBlank(7)],
                       "reported, then killed before the blank close: closed blank, never searched")
        XCTAssertEqual(D.recoveryPlan(pending: [], open: D.blank(7), done: [:], blanks: [D.blank(7)]), [], "the SDK's own blank take: left as it is")
        XCTAssertEqual(D.recoveryPlan(pending: [9], open: D.blank(7), done: [:], blanks: [D.blank(7)]), [.search(9)])
    }
}
