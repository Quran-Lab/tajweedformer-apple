import Foundation

/// SDK 4.1.0: one ayah search per take. A take that ended with its Heads is counted from one source (17.1): the app's
/// report when the app makes one, else the Core's search of the take's units. The search waits for the report: a report
/// made during the take, within `window` seconds after it, or before the next take starts decides the take, its range
/// is counted and the search never runs for it; with none by then, the search runs and its range (or nothing found) is
/// counted. Meanwhile the take's units stay in the Core's recited journal, open, so a process killed in between
/// counts the take at its next start (17.6's recovery, `ProtectedRuntime.prepareRecited`).
///
/// A take the app reported, cancelled or ended without audio is closed in the journal without a search: a blank take
/// takes its place there (the C SDK's `tf__recited_cancel`), so the recovery at a start never searches its units.
///
/// Tried before (to 4.0.5): the search ran at every take's end (and at a live swap), also for a take the app reported,
/// whose range then counted only when the search found nothing.
final class RecitedDecision: @unchecked Sendable {
    /// How long after the take's end the app's report still decides it (seconds); tests shorten it.
    static let window = Locked<TimeInterval>(30)
    /// The decision that waits for the app's report. One at a time: the Core's journal holds one open take, and the
    /// next take's start (`settle`) or the next decision ends it first.
    private static let waiting = Locked<RecitedDecision?>(nil)

    let take: UInt64
    private enum State { case open, reporting, searching, decided }
    private let lock = NSLock()
    private var state = State.open
    private var measured: CoreRecited?
    /// Late reports that came while the search ran: counted once it ends, paired with its range (17.9).
    private var late: [SessionShared.Recited] = []
    /// The work in flight (a report's close and count, a search and its count), done off the caller's thread and never
    /// under the decision's lock: `reportRecited` is the app's call, often on the main thread, and a Core call waits
    /// while the Core installs or opens a model. The next take's start waits for it (`settle`).
    private let work = DispatchGroup()
    /// The Core's search of the take's units (`qlc_recited_finish`).
    private let search: @Sendable () -> CoreRecited?
    /// The take closed in the journal without a search: a blank take in its place.
    private let close: @Sendable () -> Void
    /// The take counted (17.1): the search's range, or the app's report.
    private let count: @Sendable (_ measured: CoreRecited?, _ report: SessionShared.Recited?) -> Void
    /// A take that counts nothing (cancelled, failed, no audio): its pending entry goes (17.6).
    private let dropped: @Sendable () -> Void
    /// A report that came after the search: its outcomes, paired with the search's range (17.9).
    private let lateCount: @Sendable (_ measured: CoreRecited?, _ report: SessionShared.Recited) -> Void

    init(take: UInt64, search: @escaping @Sendable () -> CoreRecited?, close: @escaping @Sendable () -> Void,
         count: @escaping @Sendable (_ measured: CoreRecited?, _ report: SessionShared.Recited?) -> Void,
         dropped: @escaping @Sendable () -> Void,
         late: @escaping @Sendable (_ measured: CoreRecited?, _ report: SessionShared.Recited) -> Void = { (m: CoreRecited?, r: SessionShared.Recited) in
             QuranLab.countRecited(take: nil, measured: m, report: r, late: true)
         }) {
        self.take = take
        self.search = search
        self.close = close
        self.count = count
        self.dropped = dropped
        lateCount = late
    }

    /// A take of the Core `host`'s journal, counted into the Client's analytics. SDK 4.1.0 (ANALYTICS_40 22.8 item 4): the
    /// blank take's id is persisted before it goes into the Core, so a recovery leaves the SDK's own blank take as it is.
    convenience init(take: UInt64, host: CoreHost) {
        self.init(take: take,
                  search: { host.recitedFinish(take, flags: RecitedSwitch.flags) },
                  close: {
                      QuranLab.cloud?.analytics.recitedBlank(Self.blank(take))
                      _ = host.recitedBegin(Self.blank(take))
                  },
                  count: { (range: CoreRecited?, report: SessionShared.Recited?) in
                      QuranLab.countRecited(take: take, measured: range, report: report, late: false)
                  },
                  dropped: { QuranLab.cloud?.analytics.recitedDropped(take) })
    }

    /// The blank take that closes `take` without a search (its id never one the SDK draws for a take of its own, but a
    /// take id like any other to the Core).
    static func blank(_ take: UInt64) -> UInt64 { take ^ 0x9e37_79b9_7f4a_7c15 }

    /// The range the search counted, once it ran (a later report's outcomes are paired with it, 17.9); nil before it
    /// ran, when it found nothing, and for a take the app's report decided.
    var range: CoreRecited? { lock.lock(); defer { lock.unlock() }; return measured }

    /// Whether the take is decided (reported, searched or dropped), its work done.
    var isDecided: Bool { lock.lock(); defer { lock.unlock() }; return state == .decided }

    /// The app's report. When nothing decided the take yet it does: its range is counted and the take closes without a
    /// search, off the caller's thread, and the decision waits as one in flight (the next take's start waits for its
    /// close in the journal: a report made during the take that was not waited for could have its blank take replace
    /// the next take's entry). While the search runs it is kept and counted once the search
    /// ends, paired with its range, and the caller is never held. True when the decision took it;
    /// false once the search has counted (the caller counts it late, with `range`).
    @discardableResult
    func report(_ r: SessionShared.Recited) -> Bool {
        lock.lock()
        switch state {
        case .open:
            state = .reporting
            work.enter()
            lock.unlock()
        case .searching:
            late.append(r)
            lock.unlock()
            return true
        case .reporting:
            lock.unlock()
            return true
        case .decided:
            lock.unlock()
            return false
        }
        register()
        DispatchQueue.global(qos: .utility).async {
            // 22.8 item 2: the report persisted with the take first (counted from the app's range, the take no longer
            // pending), then the Core's take closed blank: a kill in between leaves a reported take open, which the
            // recovery closes blank and never searches (to 22.8 the close came first, and a kill in between lost the
            // report)
            self.count(nil, r)
            self.close()
            self.finished()
        }
        return true
    }

    /// Waits until the work in flight is done (at once when there is none). Tests; the SDK waits by suspending (`settle`).
    func awaitReported() { work.wait() }

    /// No report came in time: the search runs now and its range is counted, with no lock held across it. A report that
    /// comes meanwhile is kept for after it; another expire or a report's work in flight leaves it as it is.
    func expire() {
        lock.lock()
        guard state == .open else {
            lock.unlock()
            return
        }
        state = .searching
        work.enter()
        lock.unlock()
        let r = search()
        lock.lock()
        measured = r
        let after = late
        late = []
        lock.unlock()
        count(r, nil)
        for l in after { lateCount(r, l) }
        finished()
    }

    /// A take that counts nothing: closed without a search, its pending entry gone.
    func drop() {
        lock.lock()
        guard state == .open else {
            lock.unlock()
            return
        }
        state = .decided
        lock.unlock()
        // its pending entry first, then the blank close: a kill in between leaves the take open and not pending, which
        // the recovery closes blank, never counting it
        dropped()
        close()
        Self.waiting.withLock { if $0 === self { $0 = nil } }
    }

    /// The take waits for the app's report: `window` seconds, or until the next take starts (`settle`).
    func awaitReport() {
        register()
        let wait = Self.window.withLock { $0 }
        Task.detached(priority: .utility) { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0, wait) * 1_000_000_000))
            self?.expire()
        }
    }

    /// This decision is the one the next take's start waits for; one that waited before it is decided first (off the
    /// caller's thread).
    private func register() {
        let earlier = Self.waiting.withLock { (w: inout RecitedDecision?) -> RecitedDecision? in
            defer { w = self }
            return w
        }
        if let earlier, earlier !== self { DispatchQueue.global(qos: .utility).async { earlier.expire() } }
    }

    /// The work in flight ended: decided.
    private func finished() {
        lock.lock()
        state = .decided
        lock.unlock()
        Self.waiting.withLock { if $0 === self { $0 = nil } }
        work.leave()
    }

    /// The next take starts (on any engine of the Core): the take that still waits for its report is decided first, and
    /// a report's close in the journal is done before the next take begins there. Waited for by suspending: the search
    /// and the wait run on a queue of their own, never on the caller's.
    static func settle() async {
        guard let d = waiting.withLock({ $0 }) else { return }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .utility).async {
                d.expire()
                d.work.notify(queue: .global(qos: .utility)) { c.resume() }
            }
        }
    }

    /// SDK 4.1.0 (ANALYTICS_40 22.8 item 1): the Client's close ends the report window of the take that waits: with no
    /// report it is searched now, off the caller's thread.
    static func clientClosed() {
        guard let d = waiting.withLock({ $0 }) else { return }
        DispatchQueue.global(qos: .utility).async { d.expire() }
    }

    /// SDK 4.1.0 (ANALYTICS_40 22.8 item 4): what the recovery at a start does with the Core's journal: each take still
    /// pending (no report: a reported take is counted and leaves the pending list in one write) is counted from the
    /// result the journal stored when it was finished, else searched once; the take open in the journal that is not
    /// pending is a reported take whose blank close did not happen (closed blank now, never searched) or the SDK's own
    /// blank take (left as it is).
    enum RecoveryStep: Equatable, Sendable {
        case stored(UInt64, CoreRecited?)
        case search(UInt64)
        case closeBlank(UInt64)
    }

    static func recoveryPlan(pending: [UInt64], open: UInt64?, done: [UInt64: CoreRecited?], blanks: Set<UInt64>) -> [RecoveryStep] {
        var out: [RecoveryStep] = []
        for id in pending {
            if let r = done[id] { out.append(.stored(id, r)) } else { out.append(.search(id)) }
        }
        if let open, !pending.contains(open), !blanks.contains(open) { out.append(.closeBlank(open)) }
        return out
    }

    /// ANALYTICS_40 17.6, 22.8 item 4: a take opens in the journal with its pending entry saved
    /// first, then the Core's `qlc_recited_begin`: a kill in between leaves a pending entry and no take (the recovery's
    /// finish of it counts it, as a take with nothing found), never a take the Core holds open with no entry (which the
    /// recovery would take for a reported take and close blank, so it would never be counted). A begin the Core refuses
    /// takes the entry back.
    static func open(take: UInt64, pending: () -> Void, begin: () -> Bool, dropped: () -> Void) -> Bool {
        pending()
        guard begin() else {
            dropped()
            return false
        }
        return true
    }

    /// Tests: the decision that waits, if any.
    static var pending: RecitedDecision? { waiting.withLock { $0 } }
}
