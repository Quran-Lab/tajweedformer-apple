import Foundation
import QuranLabCore

/// Installs and updates the model from the CDN: the revision the remote config names (or the pinned one), the CPU set
/// of this device's download profile only (`DownloadProfile`), resumable, every file verified. A first install
/// activates at once; an update of a model in use becomes current at the next load. The Neural Engine's files are
/// never part of an install: the promotion pipeline fetches them later (`installAccelerator`), after the first
/// session. SDK 4.0.2 (section 33): nothing here waits for a kind of network; every request goes out on whatever
/// network the device has (to 4.0.1 an update, another context's files and the accelerator's build waited for an
/// unmetered one).
actor ModelUpdater {
    enum Outcome: Sendable {
        /// The revision is current and the context's files are on disk.
        case upToDate(revision: String)
        /// Installed (and current, when asked to activate).
        case installed(ModelFolder, InstallReport)
        /// Downloaded and verified; it becomes current at the next load.
        case pending(revision: String)
        /// Not attempted now (no developer key; no revision known yet), or put off for its failure (no answer at all,
        /// no room). Tried again at the next check.
        case deferred(String)
        case failed(RecognizerError)
    }

    let store: ModelStore
    private let client: @Sendable () -> CDNClient?
    /// The signed config's `inference.context`, when it names one.
    private let inferenceContext: @Sendable () -> String?
    /// Whether this install may fetch a CoreML build at all (the OS runs it and the app allows it).
    nonisolated let coreML: Bool
    private let record: @Sendable (AnalyticsEvent) -> Void
    private let report: @Sendable (RecognizerError, String) -> Void
    /// The refusal that stops the model now, when one is remembered (SPEC 15.3): nothing is put on the device
    /// while it holds.
    private let stopped: @Sendable () -> ModelGate.Refusal?
    /// SDK 4.0: the protected model of the Client (the lease, the Core's install of each encrypted file).
    private let protected: @Sendable () -> ProtectedRuntime?
    private let retryPauses: [TimeInterval]
    /// The background transport, its policy and the hand-over's state, when this install has one.
    private let background: (transport: any BackgroundRangeTransport, policy: BackgroundDownloadPolicy, handOver: DownloadHandOver)?
    /// Whether a background transfer sends the developer key beside the token, as the signed config says now.
    private let keyInBackground: @Sendable () -> Bool
    /// SDK 4.0.5 (SPLIT_40 35.2): what a CPU-set download is told at its start (nil: no split, nothing counted).
    private let splitPlan: @Sendable () async -> SplitPlan?
    /// SDK 4.0.5 (35.9 `arms`): a CPU-set download ended (`failed` false) or failed, inside the share (`acted`) or not.
    private let arm: @Sendable (_ acted: Bool, _ failed: Bool) -> Void
    /// SDK 4.0.5 (34.9.1): a file's `bad_body` on the host of its last byte (nothing with telemetry off).
    private let badBody: @Sendable (_ host: String) -> Void
    /// The background range tasks that were cancelled before they ended, since this updater was made.
    nonisolated let abandonedRanges = Locked(0)
    /// `whenResigning`: the tasks cancelled, and the bytes they had fetched that were dropped, when the app was
    /// active again without having been in the background; since this updater was made.
    nonisolated let droppedForNothing = Locked<(tasks: Int, bytes: Int64)>((0, 0))
    /// Who wants the bytes of an install as they are done (`client.prefetch`). Every install reports to the relay, so
    /// a listener that comes while one is running (the launch's own update check may have started it) gets its
    /// progress from where it stands.
    nonisolated let progress = ProgressRelay()
    /// The last failed install and its cause: the stage it was at, what answered, whether part of
    /// the build was on the device. Cleared when a run starts.
    struct RunFailure: Sendable {
        let error: RecognizerError
        let cause: ErrorCause
    }
    nonisolated let lastFailure = Locked<RunFailure?>(nil)
    /// SDK 4.0.5 (STEERING_40 34.9.2): told when a download of model files ends: its files in place (`false`), or its
    /// failure given to its caller (`true`). A cancelled call is neither.
    nonisolated let downloadEnded = Locked<(@Sendable (_ failed: Bool) -> Void)?>(nil)
    /// SDK 4.0.5: the builds the Client's start resumed in this process (their downloads count
    /// `continued.start`), and the time from the Client's creation to the first byte of the first resumed request, ms,
    /// counted once (`resume_ms`) in the entry of the download it belongs to.
    nonisolated let startResumed = Locked<Set<String>>([])
    /// The Client's creation, `DispatchTime` ms; the first byte of the first resumed request after it, ms from it; and
    /// whether it was counted.
    nonisolated let createdMs = Locked<Int?>(nil)
    nonisolated let resumeMs = Locked<(ms: Int?, counted: Bool)>((nil, false))

    static func nowMs() -> Int { Int(DispatchTime.now().uptimeNanoseconds / 1_000_000) }

    /// The bucket of `resume_ms`, once per process, once its first byte came.
    nonisolated func resumeBucket() -> Int? {
        resumeMs.withLock { (v: inout (ms: Int?, counted: Bool)) -> Int? in
            guard let ms = v.ms, !v.counted else { return nil }
            v.counted = true
            return ContinuityRules.resumeBucket(ms: ms)
        }
    }

    /// The first byte of a resumed request of the start's resume: its time from the Client's creation, once.
    nonisolated func resumedFirstByte() {
        guard let created = createdMs.withLock({ $0 }) else { return }
        let now = Self.nowMs()
        resumeMs.withLock { if $0.ms == nil { $0.ms = max(0, now - created) } }
    }

    private func ended(_ error: RecognizerError?) {
        if case .cancelled? = error { return }
        downloadEnded.withLock { $0 }?(error != nil)
    }

    func setProgress(_ p: (@Sendable (Int64, Int64) -> Void)?) { progress.listen(p) }

    init(store: ModelStore, client: @escaping @Sendable () -> CDNClient?, inferenceContext: @escaping @Sendable () -> String? = { nil },
         coreML: Bool = DownloadProfile.osRunsCoreML,
         record: @escaping @Sendable (AnalyticsEvent) -> Void = { _ in },
         report: @escaping @Sendable (RecognizerError, String) -> Void = { _, _ in },
         stopped: @escaping @Sendable () -> ModelGate.Refusal? = { nil },
         retryPauses: [TimeInterval] = ModelInstaller.standardRetryPauses,
         background: (transport: any BackgroundRangeTransport, policy: BackgroundDownloadPolicy, handOver: DownloadHandOver)? = nil,
         keyInBackground: @escaping @Sendable () -> Bool = { true },
         protected: @escaping @Sendable () -> ProtectedRuntime? = { ProtectedRuntime.current.withLock { $0 } },
         splitPlan: @escaping @Sendable () async -> SplitPlan? = { nil },
         arm: @escaping @Sendable (_ acted: Bool, _ failed: Bool) -> Void = { _, _ in },
         badBody: @escaping @Sendable (_ host: String) -> Void = { _ in }) {
        self.keyInBackground = keyInBackground
        self.badBody = badBody
        self.splitPlan = splitPlan
        self.arm = arm
        self.stopped = stopped
        self.protected = protected
        self.background = background
        self.retryPauses = retryPauses
        self.store = store
        self.client = client
        self.inferenceContext = inferenceContext
        self.coreML = coreML
        self.record = record
        self.report = report
    }

    /// One install that is running, and who waits for it.
    private struct Run {
        let id: UUID
        let task: Task<Outcome, Never>
        var waiters: [UUID: CheckedContinuation<Outcome, Never>]
        /// A download ahead of use (`client.prefetch`) asked for this install: it goes on to its end whoever stops
        /// waiting.
        var kept: Bool
        /// The last waiter left and the install was told to stop: a caller that comes now starts it again, after it.
        var stopping = false
    }
    private var runs: [String: Run] = [:]
    /// SDK 4.0.5: the Core ML builds' downloads under way, by build, context and kind of build.
    private var acceleratorRuns: [String: Task<Result<InstallReport, RecognizerError>, Never>] = [:]

    /// 4.0.1: the model ids with an install under way (its download folder is being written): another model's
    /// install never removes them (`ModelStore.removeOtherModels`).
    func runningModelNames() -> Set<String> {
        Set(runs.keys.compactMap { $0.split(separator: "@", maxSplits: 1).first.map(String.init) })
    }

    /// 4.0.1: the model ids among `names` whose download the system's background session still carries (ranges
    /// handed to it before the app stopped, for an install the next call goes on with): never removed either.
    func backgroundModelNames(among names: [String]) async -> Set<String> {
        guard let background else { return [] }
        var out: Set<String> = []
        for name in names {
            let tasks = await background.transport.pending(prefix: store.root.lastPathComponent + "/" + name + "/")
            if !tasks.isEmpty { out.insert(name) }
        }
        return out
    }

    /// Brings `id` to the build `cdnRevision` (the first 40 hex digits of the SHA-256 of its manifest; `version` is
    /// the model version the config names for it) with `context`'s files (nil: the config's `inference.context` when
    /// the build has it, else the manifest's default context). Concurrent calls for the same model share one run.
    ///
    /// Cancelling a caller ends that caller's wait and nothing else (SPEC 16.3): it gets `cancelled` at once, and
    /// the install goes on while another caller waits for it, or when a `prefetch` asked for it (`keep`). When the
    /// last waiter is gone and no `prefetch` asked, the part that runs in the app stops (the request in flight ends
    /// and a pause before a retry ends at once); what is on disk stays, what was handed to the system's background
    /// session runs on, and the next call goes on from there.
    /// Tried before (the first candidate, never released): a cancelled caller cancelled the install it had
    /// started or joined, also under the callers that were still waiting for it.
    /// SDK 4.0.5: `by` says who asked (`app`, or `sdk` for the launch's update check), for the
    /// owed record; `manifest` is the signed manifest an owed record kept (verified again), so the Client's start
    /// resumes without fetching it again.
    /// SDK 4.0.5 (ATTEST_40.md 40.2 item 4): the signed manifest of `cdnRevision` alone, for a lease the background asks
    /// before any model is on the device: the CDN's manifest, verified, its key id the config's. No model file.
    func manifestForLease(_ id: ModelID, revision cdnRevision: String, version: String?, keyID: String?) async -> ModelManifest? {
        guard let client = client() else { return nil }
        do throws(RecognizerError) {
            let m = try await client.manifest(id, revision: cdnRevision, version: version)
            try m.checkKeyID(keyID)
            return m
        } catch {
            return nil
        }
    }

    func update(_ id: ModelID, to cdnRevision: String, version: String? = nil, keyID: String? = nil, context: String? = nil,
                activate: Bool, keep: Bool = false, by: String = "app", manifest: ModelManifest? = nil) async -> Outcome {
        let key = id.name + "@" + cdnRevision + "#" + (context ?? "")
        let me = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (waiter: CheckedContinuation<Outcome, Never>) in
                self.join(key, me, waiter, keep: keep) {
                    // one operation for the causes it makes (4.0.1, RequestTrace)
                    await RequestTrace.scope { await self.run(id, cdnRevision, version, keyID, context, activate, by: by, stored: manifest) }
                }
            }
        } onCancel: {
            Task { await self.leave(key, me) }
        }
    }

    /// A caller comes to wait for the install `key`, which is started when it does not run.
    private func join(_ key: String, _ me: UUID, _ waiter: CheckedContinuation<Outcome, Never>, keep: Bool,
                      _ work: @escaping @Sendable () async -> Outcome) {
        // a caller that was cancelled before it came starts nothing and waits for nothing
        if Task.isCancelled {
            waiter.resume(returning: .failed(.cancelled))
            return
        }
        if var run = runs[key], !run.stopping {
            run.waiters[me] = waiter
            run.kept = run.kept || keep
            runs[key] = run
            return
        }
        // an install that was told to stop ends first: two never write the same download folder
        let earlier = runs[key]?.task
        let id = UUID()
        let task = Task { () -> Outcome in
            if let earlier { _ = await earlier.value }
            let out = await work()
            await self.finished(key, id, out)
            return out
        }
        runs[key] = Run(id: id, task: task, waiters: [me: waiter], kept: keep)
    }

    /// The install `key` has ended: everyone who waits for it gets its outcome.
    private func finished(_ key: String, _ id: UUID, _ out: Outcome) {
        guard let run = runs[key], run.id == id else { return }
        runs[key] = nil
        for waiter in run.waiters.values { waiter.resume(returning: out) }
    }

    /// A caller was cancelled: its wait ends now. The install stops only when nobody waits for it any more and no
    /// `prefetch` asked for it.
    private func leave(_ key: String, _ me: UUID) {
        guard var run = runs[key], let waiter = run.waiters.removeValue(forKey: me) else { return }
        waiter.resume(returning: .failed(.cancelled))
        if run.waiters.isEmpty, !run.kept, !run.stopping {
            run.stopping = true
            run.task.cancel()
        }
        runs[key] = run
    }

    /// The working files of a download in `folder`, at any depth: partial files, their validators, ranges that a
    /// background task delivered, a whole file that was on its way (`<file>.part` and everything named after it).
    /// They are removed before the folder is put in place: a range that a background task delivered after its
    /// file was finished must not become a file of the installed build.
    static func pruneWorkingFiles(_ folder: URL) {
        let fm = FileManager.default
        let all = (fm.enumerator(atPath: folder.path)?.allObjects as? [String]) ?? []
        for name in all where name.hasSuffix(".part") || name.contains(".part.") {
            try? fm.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    /// The download folders of other builds of the model, left by an earlier process (`.download-<build>` beside
    /// `folder`): they are removed, and the background tasks that still belong to them are cancelled, since what
    /// they bring has no place any more.
    private func pruneOtherDownloads(beside folder: URL) async {
        let fm = FileManager.default
        let parent = folder.deletingLastPathComponent()
        let root = store.root.path.hasSuffix("/") ? store.root.path : store.root.path + "/"
        let names = ((try? fm.contentsOfDirectory(atPath: parent.path)) ?? []).filter { $0.hasPrefix(".download-") && $0 != folder.lastPathComponent }
        for name in names {
            let other = parent.appendingPathComponent(name)
            if let background, other.path.hasPrefix(root) {
                let relative = store.root.lastPathComponent + "/" + String(other.path.dropFirst(root.count))
                _ = await background.transport.cancel(prefix: BackgroundRange.prefix(folder: relative))
            }
            try? fm.removeItem(at: other)
        }
    }

    /// What an install into `folder` needs to hand its ranges to the background transport; nil without one, or
    /// for a folder outside the store. SDK 4.0: the ranges are of the files in the model folder the build's lease
    /// answer named (`source`), the CDN form (ciphertext), which the Core installs once the file is whole.
    private func plan(_ client: CDNClient, _ source: CDNFileSource, into folder: URL) -> BackgroundPlan? {
        guard let background, background.policy != .off else { return nil }
        let root = store.root.path.hasSuffix("/") ? store.root.path : store.root.path + "/"
        guard folder.path.hasPrefix(root) else { return nil }
        let relative = store.root.lastPathComponent + "/" + String(folder.path.dropFirst(root.count))
        let counter = abandonedRanges
        let sendsKey = keyInBackground
        let stop = stopped
        let droppedCounter = droppedForNothing
        return BackgroundPlan(transport: background.transport, policy: background.policy, handOver: background.handOver, folder: relative,
                              request: { (path: String, lower: Int64, upper: Int64, size: Int64, validator: String?) async -> URLRequest? in
                                  // 4.0.1 (28.4): on the host the file's next attempt asks, the validator only to its host
                                  await source.backgroundRequest(path, lower: lower, upper: upper, size: size, validator: validator,
                                                                 sendsKey: sendsKey())
                              },
                              abandoned: { n in counter.withLock { $0 += n } },
                              stopped: { stop()?.error },
                              dropped: { tasks, bytes in droppedCounter.withLock { $0 = ($0.tasks + tasks, $0.bytes + bytes) } })
    }

    /// The context to install: the caller's, else the config's when the manifest has it, else the manifest's default.
    private func resolve(_ context: String?, _ m: ModelManifest) -> String {
        if let context { return context }
        if let c = inferenceContext(), m.contexts.contains(c) { return c }
        return m.defaultContext
    }

    private func run(_ id: ModelID, _ cdnRevision: String, _ version: String?, _ keyID: String?, _ context: String?,
                     _ activate: Bool, by: String = "app", stored: ModelManifest? = nil) async -> Outcome {
        lastFailure.withLock { $0 = nil }
        // SDK 4.1.0: the sentinels a death left, before any other work of the update
        sentinelsAtStart()
        // The device's key store first (SPEC 15.2): when it fails, nothing is opened, nothing is deleted and nothing
        // is downloaded; the next call tries again.
        if case .failed(let why) = store.installKeys.load() { return .failed(.storageFailed(InstallRecord.keyStoreMessage(why))) }
        // A Client the server has refused downloads nothing: the remembered refusal is the answer, whichever side
        // it came from. A refusal of a model request is dropped by `client.model()` and `prefetch` before they
        // come here, once the API has accepted the key since (`QuranLabCloud.modelStop`); the launch's own update
        // check does not drop one, so without such a call it asks nothing.
        // Tried before (3.1.0 to 3.1.2): a refusal of a model request did not stop the request here, so every
        // launch asked the CDN again, whether or not the API had accepted the key.
        if let stop = stopped() { return .failed(stop.error) }
        var current = store.currentRevision(id)
        var currentDir = current.map { store.base(id).appendingPathComponent($0) }
        // A model in the store that this Client did not download itself (no valid install record of this device) is
        // not opened and nothing is added to it: it is deleted, and the build is downloaded as on a first install.
        if let dir = currentDir {
            switch store.standing(of: dir) {
            case .own(.installed):
                break
            case .keyStoreFailed(let why):
                return .failed(.storageFailed(InstallRecord.keyStoreMessage(why)))
            case .unreadable(let why):
                // the build's install record or manifest cannot be read now: nothing is deleted or downloaded
                return .failed(.storageFailed(InstallRecord.unreadableMessage(why)))
            case .own(.downloading), .notOwn:
                store.discard(id, folder: dir)
                current = nil
                currentDir = nil
            }
        }
        let isCurrent = current.map { store.sourceRevision(id, revision: $0) == cdnRevision || $0 == cdnRevision } ?? false
        if isCurrent, let dir = currentDir, let m = try? ModelFolder.open(directory: dir, verifier: store.verifier, expecting: id),
           m.isUsable(context: resolve(context, m.manifest)) {
            return activate ? .installed(m, InstallReport()) : .upToDate(revision: m.revision)
        }
        if !activate, let p = store.pendingRevision(id), store.sourceRevision(id, revision: p) == cdnRevision {
            return .pending(revision: p)
        }
        // SDK 4.1.0 (an update never bricks an install): a build that failed its trial open on this device is not
        // downloaded again until the config names another one. With no current build (a first install,
        // or one whose folder was discarded) the record does not hold: the app's own open is the trial then
        if current != nil, !isCurrent, let failed = store.trialFailed(id) {
            if failed == cdnRevision { return .deferred("\(cdnRevision) did not open on this device; another build is awaited") }
            store.setTrialFailed(id, build: nil)
        }
        // an update to make current now whose trial was not now waits out its hold
        if current != nil, !isCurrent, activate, store.trialHeld(id, build: cdnRevision) {
            return .deferred("\(cdnRevision) waits for its next trial open")
        }
        // SDK 4.1.1: a first install of a build whose files are on the device already (another key's
        // build in use: the folders are shared) verifies them and asks its lease, as any first install, and downloads
        // nothing again
        if current == nil, let shared = store.installedRevision(id, build: cdnRevision),
           let m = try? ModelFolder.open(directory: store.base(id).appendingPathComponent(shared), verifier: store.verifier, expecting: id),
           m.isUsable(context: resolve(context, m.manifest)) {
            return await installStored(m, id: id, revision: shared, keyID: keyID)
        }
        // SDK 4.0.2 (section 33): a first install, an update and another context's files alike go on whatever network
        // the device has. To 4.0.1 everything but a first install waited for an unmetered network here, so another
        // context's files (`isCurrent` below) on mobile data were `deferred`, and a Session on it got `model_missing`
        guard let client = client() else { return .deferred("no developer key configured") }
        // the learner may leave the app while this runs: the system is asked for the time it gives a task that is
        // under way, and gets it back however this ends
        let endGrace = await InstallGrace.begin()
        defer { endGrace() }
        var report = InstallReport()
        let profileName = "apple-cpu"
        let relay = progress
        defer { relay.ended() }
        // where the run is, for the error report
        var stage = "manifest"
        // SDK 4.0.5 (35.2): the switch as the config in force says it at the download's start
        var split: SplitPlan?
        // SDK 4.0.5 (34.9.7): the download's source, whose hosts its end is counted on
        var traced: CDNFileSource?
        // SDK 4.1.0: an update's trial as it goes, its fetch first (the manifest's included)
        let trial: TrialRun? = !isCurrent && current != nil ? TrialRun(stage: .fetch) : nil
        // SDK 4.0.5 (38.5): this build's download was resumed by the Client's start
        let fromStart = startResumed.withLock { $0.remove(cdnRevision) != nil }
        // SDK 4.0.5 (38.3): the owed record, before the download's first request; kept by everything but its end
        // ready, a removal of the models and a stop
        var owed = OwedDownload(id: id, build: cdnRevision, version: version, keyID: keyID, context: context,
                                kind: isCurrent ? "context" : current == nil ? "first_install" : "update", by: by, activate: activate)
        // SDK 4.1.1: whose install it is: only that key's Client goes on with it
        owed.key = store.key
        // what an earlier call or process kept of this download: the folder a lease answer named and the manifest stay
        // in the record until this run has its own
        if let earlier = OwedDownloads.stored(owed, root: store.root) {
            owed.base = earlier.base
            owed.manifest = earlier.manifest
        }
        OwedDownloads.write(owed, root: store.root)
        do throws(RecognizerError) {
            // 38.5 item 2: the manifest an owed record kept, verified again; else the server's
            let manifest: ModelManifest
            if let stored, stored.modelID == id.name {
                manifest = stored
            } else {
                manifest = try await client.manifest(id, revision: cdnRevision, version: version)
            }
            if let raw = manifest.raw {
                owed.manifest = raw.base64EncodedString()
                OwedDownloads.write(owed, root: store.root)
            }
            // SDK 4.0: the build's key id is the one the signed config names beside the build
            try manifest.checkKeyID(keyID)
            let ctx = resolve(context, manifest)
            guard manifest.contexts.contains(ctx) else { throw RecognizerError.invalidArgument("context \(ctx) is not in \(id) \(cdnRevision)") }
            // the CPU set only: the accelerator's files come later, from the promotion pipeline
            let profile = DownloadProfile(context: ctx, coreML: false)
            // SDK 4.0: the lease first (18.4.1): without the build key the Core installs nothing, so no ciphertext is
            // fetched that could not be installed. The answer names where the build's files are.
            // SDK 4.0.5 (38.5 item 2, 18.4.1 step 4 as 38.6 amends it): a download whose record keeps the folder an
            // earlier lease answer named, with no lease in force for its build, asks the lease beside its first request
            // and fetches from that folder meanwhile. Those bytes are of a folder an answer named, so no answer but a
            // stop drops them; the Core installs nothing before the answer (`beforeInstall`), an answer that names
            // another folder sends the rest there, and a failure of the lease ends the download with the bytes kept.
            guard let runtime = protected() else { throw RecognizerError.modelIncompatible("no Core runtime for this Client") }
            // SDK 4.1.0: an update (a build other than the one in use) downloads beside the build in
            // use with no lease and no Core call (44.2 item 1); its lease, its installs and, for a build that becomes
            // current now, its open come in one window between takes (`trialWindow`), and the lease of the build in use
            // goes back after it (44.5). An app's call waits 10 s at most for a take to end (44.7), the SDK's own until it ends
            let update = !isCurrent && current != nil
            let takeWait: TimeInterval? = by == "app" ? Self.appTakeWait : nil
            // the build in use, whose lease every window of the update puts back
            let home = update ? currentDir.flatMap { try? ModelFolder.open(directory: $0, verifier: store.verifier, expecting: id) }?.manifest : nil
            var source: CDNFileSource
            var lease: Task<Result<LeaseRecord, RecognizerError>, Never>?
            // whether an answer named the folder the files come from (38.6)
            var named = false
            if update {
                // 44.2 item 1: the folder an earlier answer named for the build (its owed record), else the folder every
                // lease answer names for it (18.4.1 step 4); its bytes stay unconfirmed until a lease names that folder
                let earlier = owed.base.flatMap { URL(string: $0) }.flatMap { ProtectedRuntime.acceptedBase($0) }
                named = earlier != nil
                source = client.source(id, revision: cdnRevision, base: earlier ?? client.folderURL(id, revision: cdnRevision))
            } else if let earlier = owed.base.flatMap({ URL(string: $0) }).flatMap({ ProtectedRuntime.acceptedBase($0) }),
               runtime.leaseInForce(manifest) == nil {
                let m = manifest
                lease = Task { () async -> Result<LeaseRecord, RecognizerError> in
                    do throws(RecognizerError) {
                        return .success(try await runtime.ensureLease(m))
                    } catch {
                        return .failure(error)
                    }
                }
                source = client.source(id, revision: cdnRevision, base: earlier)
                named = true
                SDKLatest.debugOnly("model download: the lease is asked beside the download of \(cdnRevision)")
            } else {
                stage = "lease"
                source = try await Self.leasedSource(client, runtime, manifest, id: id, revision: cdnRevision)
                named = true
            }
            // 44.4: the update's trial as it goes (its fetch first)
            let run = trial ?? TrialRun(stage: .fetch)
            var moved = false
            var placed: ModelFolder?
            while true {
                traced = source
                // 38.3: the folder a lease answer named
                if named {
                    owed.base = source.base.absoluteString
                    OwedDownloads.write(owed, root: store.root)
                }
                stage = "download"
                run.stage = .fetch
                var installer = ModelInstaller(source: source, retryPauses: retryPauses)
                installer.meter = ProgressMeter { (done: Int64, total: Int64) in relay.report(done, total) }
                // 38.8: the first byte of the start's resume, for `resume_ms`
                if fromStart { installer.firstByte = { [weak self] in self?.resumedFirstByte() } }
                split = await splitPlan()
                installer.split = split
                installer.badBody = badBody
                let into: URL
                if isCurrent, let dir = currentDir {
                    // another context of the model in use: its files go into the same folder. SDK 4.0.5 (38.4): handed to
                    // the background like the CPU set's when the app leaves (to 4.0.4 they stayed in the foreground)
                    into = dir
                    installer.background = plan(client, source, into: dir)
                } else {
                    into = store.downloadFolder(id, cdnRevision: cdnRevision)
                    let folder = into
                    await pruneOtherDownloads(beside: folder)
                    // 38.5 item 6: the owed records of the builds whose download folders went go with them
                    OwedDownloads.removeOther(id, keeping: cdnRevision, root: store.root)
                    // the install record, state `downloading`, before the first file is asked for; a download folder
                    // without this device's record of this build is deleted first, none of its files reused
                    try store.beginDownload(folder, build: manifest.build)
                    installer.background = plan(client, source, into: folder)
                }
                let target = into
                installer.install = EncryptedInstall { (f: ModelManifest.File) throws(RecognizerError) in
                    try runtime.install(manifest, decodedPath: f.localPath, in: target)
                }
                // an update's files wait on disk, whole and verified, for its window: the Core installs none of them now
                installer.holdInstalls = update
                if !update {
                    // before the Core installs a file: the lease asked beside the transfer, when one is; and (SDK 4.1.0) the
                    // end of a take on the model in use when these files go into its folder (another context of it),
                    // waited for by suspending, 10 s at most for an app's call, else until the take ends
                    let asked = lease
                    installer.beforeInstall = InstallGate { () async throws(RecognizerError) in
                        if let asked, case .failure(let e) = await asked.value { throw e }
                        guard await runtime.awaitNoTake(in: target, limit: takeWait) else { throw Task.isCancelled ? .cancelled : .sessionActive }
                    }
                }
                // SDK 4.0.5 (38.8): what an earlier call or process left is what counts as kept
                installer.keptAtStart = ModelInstaller.partials(in: into)
                let work = installer
                let download: @Sendable () async throws(RecognizerError) -> InstallReport = { () async throws(RecognizerError) -> InstallReport in
                    try await work.install(manifest, profile: profile, into: target)
                }
                if let asked = lease {
                    switch await Self.leaseBeside(asked, base: source.base, download) {
                    case .installed(let r):
                        report = r
                    case .moved(let base):
                        // another folder: the rest of the download comes from there, the lease now in force
                        source = client.source(id, revision: cdnRevision, base: base)
                        lease = nil
                        continue
                    case .failed(let e):
                        stage = "lease"
                        throw e
                    case .downloadFailed(let e):
                        throw e
                    }
                } else {
                    report = try await download()
                }
                if isCurrent, currentDir != nil {
                    await Self.cancelTasks(installer.background, profile.cpuFiles(manifest))
                    placed = try ModelFolder.open(directory: into, verifier: store.verifier, expecting: id)
                    break
                }
                let folder = into
                // a refusal that arrived while the files were on their way: nothing is put in place, and what was
                // downloaded goes
                if let stop = stopped() {
                    try? FileManager.default.removeItem(at: folder)
                    throw stop.error
                }
                if update {
                    // 44.6 item 2: a build held after a not-now past its lease is not leased again before its hold ends;
                    // its files wait on disk, owed
                    if store.trialHeld(id, build: cdnRevision) {
                        traced?.downloadEnded(ready: false)
                        return .deferred("\(cdnRevision) waits for its hold to end")
                    }
                    // the trial's lease and install (and for a build that becomes current now, its open, warm chunk and
                    // close) in one window between takes
                    stage = "install"
                    let window = await Self.trialWindow(installer, manifest, profile: profile, into: folder, base: source.base, id: id,
                                                        runtime: runtime, store: store, build: cdnRevision, context: ctx, open: activate,
                                                        home: home, takeWait: takeWait, run: run)
                    switch window {
                    case .installed:
                        break
                    case .moved(let other):
                        // 38.6: the answer names another folder: the files come from there (what came early from the first
                        // goes, 18.4.1 step 4), and the trial is not now until they are; once in a run
                        if !moved {
                            moved = true
                            named = true
                            Self.removeFetched(manifest, profile: profile, in: folder)
                            source = client.source(id, revision: cdnRevision, base: other)
                            continue
                        }
                        owed.base = other.absoluteString
                        OwedDownloads.write(owed, root: store.root)
                        traced?.downloadEnded(ready: false)
                        run.stage = .fetch
                        return trialEnded(run.decide(.offline("the lease answer names another folder")), nil, id: id, build: cdnRevision,
                                          version: manifest.version, folder: folder, owed: owed)
                    case .ended(let e):
                        traced?.downloadEnded(ready: false)
                        return trialEnded(run.decide(e), e, id: id, build: cdnRevision, version: manifest.version, folder: folder, owed: owed)
                    }
                }
                // nothing of the download's working files goes into the build: the tasks still out for this
                // folder are cancelled, and what they or an earlier attempt left is removed
                if let plan = installer.background {
                    _ = await plan.transport.cancel(prefix: BackgroundRange.prefix(folder: plan.folder))
                }
                Self.pruneWorkingFiles(folder)
                // every file of the profile is verified: the record says `installed`, and travels with the folder; the
                // switch (44.2 item 3) writes the current-build record and reads it back before the old build goes
                placed = try store.putInPlace(folder, id: id, cdnRevision: cdnRevision, build: manifest.build, current: activate || current == nil)
                break
            }
            guard let model = placed else { throw RecognizerError.storageFailed("the build was not put in place") }
            if update {
                // 44.4: an update made current now passed its trial (its death count and hold go); one left pending keeps
                // its fresh device forms for the open part of its trial in this process (`FreshForms`)
                if activate {
                    store.setTrialMark(id, nil)
                    FreshForms.ended(cdnRevision)
                }
            }
            // 38.3: ended ready, the one end that removes the owed record
            OwedDownloads.remove(owed, root: store.root)
            record(.download(revision: manifest.version.isEmpty ? cdnRevision : manifest.version, build: cdnRevision, profile: profileName,
                             bytes: report.downloadedBytes, success: true, resumed: report.resumed,
                             continuity: DownloadContinuity(report, fromStart: fromStart, resumeBucket: fromStart ? resumeBucket() : nil)))
            if let split { arm(split.shareOn, false) }
            traced?.downloadEnded(ready: true)
            ended(nil)
            SDKLatest.debugOnly("model download: finished, \(report.downloadedBytes) bytes in this call\(report.resumed ? ", resumed" : "")")
            if activate || current == nil || isCurrent { return .installed(model, report) }
            return .pending(revision: model.revision)
        } catch {
            // a refusal that stops the model arrived while this ran (met by a background task, or by the API on
            // another call): the refusal is the error, whatever the install failed on after its files went
            if let stop = stopped() { return .failed(stop.error) }
            // SDK 4.1.0: the new build's download failed (the trial's fetch): a failed download attempt in
            // the counts, as any download's, and not now for the build: no outcome report. A host or security signal
            // still goes out (`checksum_mismatch`, `signature_invalid`; `model_redirected` goes out where Apple's
            // background transfer followed the redirect); a hold when it came after the build's lease (another folder)
            if let run = trial {
                let d = run.decide(error)
                var cause = ErrorCause.of(error, stage: "download")
                cause.partial = report.downloadedBytes > 0 || report.resumed
                lastFailure.withLock { $0 = RunFailure(error: error, cause: cause) }
                if error != .cancelled {
                    record(.download(revision: version ?? cdnRevision, build: cdnRevision, profile: profileName, bytes: report.downloadedBytes,
                                     success: false, resumed: report.resumed, failure: DownloadFailure(reason: cause.reason),
                                     continuity: DownloadContinuity(report, fromStart: fromStart, resumeBucket: fromStart ? resumeBucket() : nil)))
                }
                if let split, error != .cancelled { arm(split.shareOn, true) }
                traced?.downloadEnded(ready: false)
                ended(error)
                if d.holdSeconds > 0 { store.endTrial(id, build: cdnRevision, holdSeconds: d.holdSeconds) }
                if let signal = d.signal, signal != "model_redirected" { issue.withLock { $0 }?(signal, signal, version ?? cdnRevision) }
                if by == "app", activate { return .failed(error) }
                return .deferred("not now: the download of \(cdnRevision): \(error)")
            }
            // SDK 4.1.0: a take held the model these files install into: not now. No failed download is counted or
            // reported, the files downloaded stay, and the next call goes on with them; an app's call gets
            // `session_open`, the SDK's own is put off. So is an install the Core refused for another
            // build's lease (a lease asked outside the window took the Core's lease), never a failed download
            if CoreFailure.isBusy(error) || CoreFailure.isOtherBuildsLease(error) {
                traced?.downloadEnded(ready: false)
                if by == "app" {
                    lastFailure.withLock { $0 = RunFailure(error: error, cause: ErrorCause.of(error, stage: "download")) }
                    return .failed(error)
                }
                return .deferred("not now: \(error)")
            }
            // the cause, for the error report the call's failure makes
            var cause = stage == "lease" ? ErrorCause.lease(error, runtime: protected()) : ErrorCause.of(error, stage: stage)
            cause.partial = report.downloadedBytes > 0 || report.resumed
            let failure = RunFailure(error: error, cause: cause)
            lastFailure.withLock { $0 = failure }
            // every failed download is counted, with its reason's telemetry name, the manifest's too
            record(.download(revision: version ?? cdnRevision, build: cdnRevision, profile: profileName, bytes: report.downloadedBytes,
                             success: false, resumed: report.resumed, failure: DownloadFailure(reason: cause.reason),
                             continuity: DownloadContinuity(report, fromStart: fromStart, resumeBucket: fromStart ? resumeBucket() : nil)))
            if let split {
                // a cancelled call is neither (it ended nothing)
                if case .cancelled = error {} else { arm(split.shareOn, true) }
            }
            // 34.9.7 item 3: every way a download ends other than ready, a cancel included
            traced?.downloadEnded(ready: false)
            ended(error)
            if case .offline = error { return .deferred("offline: \(error)") }
            if case .insufficientStorage = error { return .deferred(error.description) }
            self.report(error, cdnRevision)
            return .failed(error)
        }
    }

    /// SDK 4.1.1: this key's first install of a build whose files another key's record already
    /// keeps on the device: the folder verified (`ModelFolder.open`), the build's key id the config's, the lease asked as
    /// at any first install, then the build becomes this key's build in use. Nothing is downloaded.
    private func installStored(_ m: ModelFolder, id: ModelID, revision: String, keyID: String?) async -> Outcome {
        do throws(RecognizerError) {
            try m.manifest.checkKeyID(keyID)
            guard let runtime = protected() else { throw RecognizerError.modelIncompatible("no Core runtime for this Client") }
            _ = try await runtime.ensureLease(m.manifest)
            if let stop = stopped() { return .failed(stop.error) }
            try store.activate(id, revision: revision)
            return .installed(m, InstallReport())
        } catch {
            if let stop = stopped() { return .failed(stop.error) }
            lastFailure.withLock { $0 = RunFailure(error: error, cause: ErrorCause.lease(error, runtime: protected())) }
            if case .offline = error { return .deferred("offline: \(error)") }
            return .failed(error)
        }
    }

    /// The promotion pipeline's `download` stage: the accelerator files of one CoreML build (package, the context's
    /// keep table, the self-test set) into `model`'s folder, from the CDN revision the folder came from. `compact`:
    /// the compact build, for a Session that names `coreml-compact`; else the fp16 build.
    func installAccelerator(_ model: ModelFolder, context: String, compact: Bool = false) async throws(RecognizerError) -> InstallReport {
        // SDK 4.0.5 (38.7): one download per build in a process: the start's resume and the promotion's download stage
        // share it (a cancel of either ends it)
        let key = model.identity + "#" + context + (compact ? "#compact" : "")
        let task: Task<Result<InstallReport, RecognizerError>, Never>
        if let running = acceleratorRuns[key] {
            task = running
        } else {
            task = Task { () async -> Result<InstallReport, RecognizerError> in
                // SDK 4.1.0: one operation for the causes it makes (RequestTrace), as an update's run: a failure's class
                // (network with its NSURL code, http, storage, verify) is the request's
                await RequestTrace.scope { () async -> Result<InstallReport, RecognizerError> in
                    do throws(RecognizerError) {
                        return .success(try await self.installAcceleratorOnce(model, context: context, compact: compact))
                    } catch {
                        return .failure(error)
                    }
                }
            }
            acceleratorRuns[key] = task
            Task { _ = await task.value; self.acceleratorEnded(key, task) }
        }
        let result = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        return try result.get()
    }

    private func acceleratorEnded(_ key: String, _ task: Task<Result<InstallReport, RecognizerError>, Never>) {
        if acceleratorRuns[key] == task { acceleratorRuns[key] = nil }
    }

    private func installAcceleratorOnce(_ model: ModelFolder, context: String, compact: Bool) async throws(RecognizerError) -> InstallReport {
        guard coreML else { throw .neuralEngineUnavailable("CoreML downloads are off for this install") }
        // SDK 4.0.2 (section 33): on whatever network the device has (to 4.0.1 it waited for an unmetered one)
        guard let client = client() else { throw .offline("no developer key configured") }
        let endGrace = await InstallGrace.begin()
        defer { endGrace() }
        let profile = DownloadProfile(context: context, coreML: true, compact: compact)
        let name = compact ? "apple-compact" : "apple-coreml"
        guard let runtime = protected() else { throw .modelIncompatible("no Core runtime for this Client") }
        // SDK 4.0.5 (38.3): the owed record of the Core ML build, before its first request; it stays through everything
        // but its end ready, and the next Client's start goes on with it (38.5)
        var owed = OwedDownload(id: model.id, build: model.identity, version: model.version.isEmpty ? nil : model.version, keyID: nil,
                                context: context, kind: "accelerator", by: "sdk", activate: false)
        owed.variant = compact ? "compact" : nil
        if let earlier = OwedDownloads.stored(owed, root: store.root) { owed.base = earlier.base }
        OwedDownloads.write(owed, root: store.root)
        var traced: CDNFileSource?
        // SDK 4.1.0: the bytes this call brought, also when it fails (to 4.0.5 a failed download counted 0)
        let fetched = Locked<Int64>(0)
        do throws(RecognizerError) {
            let source = try await Self.leasedSource(client, runtime, model.manifest, id: model.id, revision: model.identity)
            traced = source
            owed.base = source.base.absoluteString
            OwedDownloads.write(owed, root: store.root)
            var installer = ModelInstaller(source: source, retryPauses: retryPauses)
            installer.badBody = badBody
            installer.fetched = fetched
            // SDK 4.0.5 (38.4): handed to the background when the app leaves, as the CPU set is
            installer.background = plan(client, source, into: model.directory)
            // the accelerator build is encrypted like every file: each one installed by the Core to its device form
            let manifest = model.manifest, dir = model.directory
            installer.install = EncryptedInstall { (f: ModelManifest.File) throws(RecognizerError) in
                try runtime.install(manifest, decodedPath: f.localPath, in: dir)
            }
            // SDK 4.1.0: the Core installs a file the open model reads only between takes: the take's end is waited for,
            // however long (no app's call waits for this download), by suspending
            installer.beforeInstall = InstallGate { () async throws(RecognizerError) in
                guard await runtime.awaitNoTake(in: dir, limit: nil) else { throw .cancelled }
            }
            installer.keptAtStart = ModelInstaller.partials(in: model.directory)
            let r = try await installer.installAccelerator(model.manifest, profile: profile, into: model.directory)
            await Self.cancelTasks(installer.background, profile.appleFiles(model.manifest))
            OwedDownloads.remove(owed, root: store.root)
            record(.download(revision: model.version.isEmpty ? model.identity : model.version, build: model.identity, profile: name,
                             bytes: r.downloadedBytes, success: true, resumed: r.resumed, continuity: DownloadContinuity(r)))
            traced?.downloadEnded(ready: true)
            ended(nil)
            return r
        } catch {
            traced?.downloadEnded(ready: false)
            // SDK 4.1.0: not now (a take held the model, `CoreFailure.isBusy`; another build's lease in the Core) and a
            // cancel are no failed download: nothing is counted, the files downloaded stay, and the next run goes on
            if CoreFailure.isBusy(error) || CoreFailure.isOtherBuildsLease(error) || error == .cancelled { throw error }
            // a download the network stopped is counted too, and every failure says why (Apple 3.1.5; the names of
            // contract 24.8), with the bytes it brought (SDK 4.1.0; 0 to 4.0.5)
            record(.download(revision: model.version.isEmpty ? model.identity : model.version, build: model.identity, profile: name,
                             bytes: fetched.withLock { $0 }, success: false, resumed: false,
                             failure: DownloadFailure(reason: ErrorCause.of(error, stage: "download").reason)))
            ended(error)
            throw error
        }
    }

    /// One more file of a model already on the device (the reference table, which no profile downloads), into its
    /// folder: downloaded from the build the folder came from and verified against the manifest like any file.
    /// SDK 4.1.0: `takeWait`, how long the Core's install waits for a take on the model in use to end (seconds; nil: until
    /// it ends): an app's call answers within it (`sessionActive` past it), the start's resume waits.
    func install(_ file: ModelManifest.File, of model: ModelFolder, takeWait: TimeInterval? = nil) async throws(RecognizerError) {
        guard let client = client() else { throw .offline("no developer key configured") }
        guard let runtime = protected() else { throw .modelIncompatible("no Core runtime for this Client") }
        // SDK 4.0.5 (38.3): the owed record of the reference table, before its first request; it stays through everything
        // but its end ready, and the next Client's start goes on with it (38.5)
        var owed = OwedDownload(id: model.id, build: model.identity, version: model.version.isEmpty ? nil : model.version, keyID: nil,
                                context: nil, kind: "reference", by: "app", activate: false)
        if let earlier = OwedDownloads.stored(owed, root: store.root) { owed.base = earlier.base }
        OwedDownloads.write(owed, root: store.root)
        let source = try await Self.leasedSource(client, runtime, model.manifest, id: model.id, revision: model.identity)
        owed.base = source.base.absoluteString
        OwedDownloads.write(owed, root: store.root)
        var installer = ModelInstaller(source: source, retryPauses: retryPauses)
        let manifest = model.manifest, dir = model.directory
        installer.install = EncryptedInstall { (f: ModelManifest.File) throws(RecognizerError) in
            try runtime.install(manifest, decodedPath: f.localPath, in: dir)
        }
        installer.beforeInstall = InstallGate { () async throws(RecognizerError) in
            guard await runtime.awaitNoTake(in: dir, limit: takeWait) else { throw Task.isCancelled ? .cancelled : .sessionActive }
        }
        // SDK 4.0.5 (38.4): handed to the background when the app leaves, as the CPU set is
        installer.background = plan(client, source, into: dir)
        installer.keptAtStart = ModelInstaller.partials(in: dir)
        var report = InstallReport()
        try await installer.ensure(file, in: model.directory, report: &report)
        await Self.cancelTasks(installer.background, [file])
        OwedDownloads.remove(owed, root: store.root)
    }

    /// SDK 4.0.5 (38.4): the background tasks still out for `files` once they are in, cancelled. A download into a build in
    /// use cancels its own files' tasks only: another download into the same folder may have handed over its own.
    static func cancelTasks(_ plan: BackgroundPlan?, _ files: [ModelManifest.File]) async {
        guard let plan else { return }
        for f in files { _ = await plan.transport.cancel(prefix: BackgroundRange.prefix(folder: plan.folder) + f.path + "|") }
    }

    /// SDK 4.1.0: how long an app's call waits for a take to end before it goes on without the
    /// install, seconds (the bound 18.4.7.1 puts on an open's wait; 30 s to the 4.1.0 contract).
    static let appTakeWait: TimeInterval = 10

    /// What an update's window (`trialWindow`) came to.
    enum TrialWindow: Sendable {
        /// Its files installed (and, for a build that becomes current now, its open, warm chunk and close passed).
        case installed
        /// The lease answer names another folder than the one the files came from (38.6).
        case moved(URL)
        /// What ended it; the trial's stage is the run's.
        case ended(RecognizerError)
    }

    /// SDK 4.1.0: an update's window between takes, under the new build's lease (`underLease`, which puts
    /// the lease of the build in use back after it when the Core accepted the new one, 44.5): the lease (its kept one, else
    /// an attempt of the new build's own, 44.6), then the install of the files kept on disk with no request (each CDN form
    /// to its device form, unless the device forms of an earlier install are there: then not fresh), and with `open`
    /// (the build becomes current now) its open, one warm chunk and the close, which run only while no model is open in
    /// the Core: the build in use's model is never closed for it. `run` follows the stage, the lease and the freshness.
    static func trialWindow(_ installer: ModelInstaller, _ manifest: ModelManifest, profile: DownloadProfile, into folder: URL, base: URL,
                            id: ModelID, runtime: ProtectedRuntime, store: ModelStore, build: String, context: String, open: Bool,
                            home: ModelManifest?, takeWait: TimeInterval?, run: TrialRun) async -> TrialWindow {
        var installs = installer
        installs.holdInstalls = false
        installs.meter = nil
        installs.background = nil
        installs.split = nil
        installs.firstByte = nil
        installs.beforeInstall = nil
        // a file the Core refuses inside the window is the trial's end, never downloaded again there
        installs.redownloadRefused = false
        // the app's open or a take's start ends the window between files (not now, no hold)
        installs.beforeInstall = InstallGate { () async throws(RecognizerError) in
            if await runtime.windowStopRequested { throw .sessionActive }
        }
        let work = installs
        // 44.6 item 1: the free checks before any lease. A take on the open model is waited for by the window itself; an
        // open of the trial needs no model open at all
        run.stage = .wait
        if open, runtime.openManifest != nil { return .ended(.sessionActive) }
        run.stage = .lease
        do throws(RecognizerError) {
            return try await runtime.underLease(of: manifest, home: home, takeWait: takeWait,
                                                keepsLease: { (w: TrialWindow) -> Bool in
                                                    if case .installed = w { return open }
                                                    return false
                                                }) { (lease: LeaseRecord) async throws(RecognizerError) -> TrialWindow in
                run.afterLease = true
                // 38.6: the answer must name the folder the files came from
                if let named = ProtectedRuntime.acceptedBase(lease.base.flatMap { URL(string: $0) }), !Self.sameFolder(named, base) {
                    return .moved(named)
                }
                run.stage = .install
                // fresh (44.1): no device form of the build was there before this install (or this process's own trial
                // installed them). Decided before the install, so a refusal of the install itself is judged on fresh
                // forms (decided after the install passed, a refused install would never be failed)
                let before = profile.cpuFiles(manifest).filter { $0.isEncrypted && ModelInstaller.present($0, in: folder) }.count
                run.fresh = before == 0 || FreshForms.contains(build)
                do throws(RecognizerError) {
                    _ = try await work.install(manifest, profile: profile, into: folder)
                } catch {
                    // a lease asked outside the window took the Core's lease: the build's own put back with
                    // no request, and its installs once more (the files are on disk); else it ends the window
                    // never once the window was asked to end (the app took the Core's lease back)
                    if await runtime.windowStopRequested { throw RecognizerError.sessionActive }
                    guard CoreFailure.isOtherBuildsLease(error), runtime.restoreCachedLease(manifest, force: true) else { throw error }
                    _ = try await work.install(manifest, profile: profile, into: folder)
                }
                if before == 0 { FreshForms.installed(build) }
                guard open else { return .installed }
                if await runtime.windowStopRequested { throw RecognizerError.sessionActive }
                let built = try ModelFolder.open(directory: folder, verifier: store.verifier, expecting: id)
                try await runtime.trialOpen(built, context: context, run: run) { (stage: UpdateOutcomes.Stage?) in
                    store.setSentinel(id, build: build, stage: stage)
                }
                return .installed
            }
        } catch {
            return .ended(error)
        }
    }

    /// 38.6 (SDK 4.1.0): whether a lease answer's folder is the one the files came from: the same build's folder (its
    /// last path parts, `<build>/<folder>`) under a model root of Quran Lab's, whichever host serves it (the files are
    /// the same on every host and each is held to the signed manifest).
    static func sameFolder(_ named: URL, _ base: URL) -> Bool {
        let a = named.path.split(separator: "/"), b = base.path.split(separator: "/")
        let n = 3
        guard a.count >= n, b.count >= n else { return named.path == base.path }
        return Array(a.suffix(n)) == Array(b.suffix(n))
    }

    /// 18.4.1 step 4: the files fetched early from a folder an answer did not name are removed (CDN forms and their
    /// working files; no device form is made before the answer).
    static func removeFetched(_ manifest: ModelManifest, profile: DownloadProfile, in folder: URL) {
        let fm = FileManager.default
        for f in profile.cpuFiles(manifest) + profile.sampleFiles(manifest) {
            try? fm.removeItem(at: folder.appendingPathComponent(f.path))
            if !f.isEncrypted { try? fm.removeItem(at: folder.appendingPathComponent(f.localPath)) }
        }
        pruneWorkingFiles(folder)
    }

    /// SDK 4.1.0: an update's trial that ended in its window, acted on: failed (`buildFailed`), or not now
    /// (no report, no failed download; a hold when it came after the new build's lease; device forms refused when they
    /// were not fresh are removed). The CDN form stays with its owed record.
    private func trialEnded(_ d: UpdateOutcomes.Decision, _ e: RecognizerError?, id: ModelID, build: String, version: String,
                            folder: URL, owed: OwedDownload) -> Outcome {
        let error = e ?? .offline("not now")
        lastFailure.withLock { $0 = RunFailure(error: error, cause: ErrorCause.of(error, stage: "model_open")) }
        if d.outcome == .failed {
            OwedDownloads.remove(owed, root: store.root)
            buildFailed(id, build: build, version: version, code: d.reportCode ?? "trial:open:other", folders: [folder])
            return .failed(error)
        }
        endedNotNow(id, build: build, decision: d, error: e, folder: folder)
        return .deferred("not now: the trial of \(build): \(error)")
    }

    /// 44.4, Not now: the trial ended (its sentinel cleared, its freshness gone); a hold when it came after the lease; the
    /// device forms a not-fresh trial's open refused (`QLC_E_FILE`, `QLC_E_MANIFEST`) are removed, so the next trial
    /// installs fresh ones.
    nonisolated func endedNotNow(_ id: ModelID, build: String, decision d: UpdateOutcomes.Decision, error e: RecognizerError?, folder: URL) {
        store.endTrial(id, build: build, holdSeconds: d.holdSeconds)
        FreshForms.ended(build)
        if let e, let f = CoreFailure.of(e), f.status == QLC_E_FILE || f.status == QLC_E_MANIFEST {
            ProtectedRuntime.removeDeviceForms(folder)
        }
    }

    /// SDK 4.1.0: a failed build, reported once (the issue `update_failed` with
    /// `trial:<stage>:<code>`, `revision` its version; the failed-build record says it was sent) and recorded; its files
    /// in both forms, its install record, its pending pointer, its owed records and its kept lease go (none of them is
    /// the build in use's). It is neither downloaded nor tried again until the config names another build.
    nonisolated func buildFailed(_ id: ModelID, build: String, version: String?, code: String, folders: [URL]) {
        if store.recordFailed(id, build: build, code: code) {
            issue.withLock { $0 }?("update_failed", code, (version?.isEmpty == false ? version : nil) ?? build)
        }
        for f in folders { try? FileManager.default.removeItem(at: f) }
        store.dropPending(id, build: build)
        for o in OwedDownloads.all(root: store.root) where o.model == id.name && o.build == build { OwedDownloads.remove(o, root: store.root) }
        protected()?.forgetKeptLease(build)
        FreshForms.ended(build)
        store.setTrialMark(id, nil)
    }

    /// SDK 4.1.0: told a failed trial's issue and a fetch's security signal
    /// (kind, code, revision); set by the Client (its issue queue, `flags.issues`).
    nonisolated let issue = Locked<(@Sendable (_ kind: String, _ code: String, _ revision: String?) -> Void)?>(nil)

    /// SDK 4.1.0: the sentinels a process left set, read once at this Client's start before
    /// any other work of the update: each adds one to its build's deaths and is cleared. The first death is not now with a
    /// hold; the second fails the build (`trial:<stage>:crash`). A trial of this process under way is no death.
    nonisolated func sentinelsAtStart() {
        // one reading per Client, whole before any caller goes on (the start's resume and the app's open may come at once)
        sentinelsRead.withLock { (done: inout Bool) in
            guard !done else { return }
            done = true
            readSentinels()
        }
    }

    private nonisolated func readSentinels() {
        for (id, mark) in store.deathsAtStart() {
            let stage = mark.stage.flatMap { UpdateOutcomes.Stage(rawValue: $0) } ?? .open
            let d = UpdateOutcomes.decide(stage, .platform("crash"), fresh: false, afterLease: true, crashes: mark.deaths)
            if d.outcome == .failed {
                var folders = [store.downloadFolder(id, cdnRevision: mark.build)]
                if let r = store.pendingRevision(id), (store.sourceRevision(id, revision: r) ?? r) == mark.build {
                    folders.append(store.base(id).appendingPathComponent(r))
                }
                let version = folders.lazy.compactMap { try? ModelManifest.read($0) }.first?.version
                buildFailed(id, build: mark.build, version: version, code: d.reportCode ?? "trial:open:crash", folders: folders)
            } else {
                store.endTrial(id, build: mark.build, holdSeconds: d.holdSeconds)
            }
        }
    }
    private nonisolated let sentinelsRead = Locked(false)

    /// SDK 4.1.0: the open part of a pending build's trial at the app's open (its install ran in an
    /// earlier window): its lease as held or kept (no request), then under the sentinel the open, one warm chunk and the
    /// close, and on passing the switch (`commit`: the current-build record written and read back) while the window
    /// holds the new build's lease, which the switch keeps (44.5 item 6). The caller made the free checks (the files
    /// complete, no model open, no take, the lease to be had with no request). The outcome is acted on: failed
    /// (`buildFailed`), not now (`endedNotNow`; a pending folder whose forms were refused goes, so the next update
    /// downloads and installs it fresh).
    nonisolated func trialPending(_ folder: ModelFolder, id: ModelID, build: String, context: String, home: ModelManifest?,
                                  commit: @escaping @Sendable () -> Bool) async -> UpdateOutcomes.Decision {
        let run = TrialRun(stage: .lease, fresh: FreshForms.contains(build))
        let store = self.store
        var failure: RecognizerError?
        if let runtime = protected() {
            do throws(RecognizerError) {
                _ = try await runtime.underLease(of: folder.manifest, home: home, takeWait: 0, offline: true,
                                                 keepsLease: { (switched: Bool) -> Bool in switched }) {
                    (_: LeaseRecord) async throws(RecognizerError) -> Bool in
                    run.afterLease = true
                    try await runtime.trialOpen(folder, context: context, run: run) { (stage: UpdateOutcomes.Stage?) in
                        store.setSentinel(id, build: build, stage: stage)
                    }
                    // passed: the switch (44.2 item 3), under the new build's lease
                    guard commit() else { throw RecognizerError.storageFailed("the current-build record was not written and read back") }
                    return true
                }
            } catch {
                failure = error
            }
        } else {
            // 44.4: no runtime to open the build in: not now
            run.stage = .open
            failure = .offline(UpdateOutcomes.noRuntime + " to try the build")
        }
        let d = run.decide(failure)
        switch d.outcome {
        case .passed:
            store.setTrialMark(id, nil)
            FreshForms.ended(build)
        case .failed:
            buildFailed(id, build: build, version: folder.version, code: d.reportCode ?? "trial:open:other", folders: [folder.directory])
        case .notNow:
            let refused = failure.flatMap { CoreFailure.of($0) }.map { $0.status == QLC_E_FILE || $0.status == QLC_E_MANIFEST } ?? false
            endedNotNow(id, build: build, decision: d, error: failure, folder: folder.directory)
            if refused { store.dropPending(id, build: build) }
        }
        return d
    }

    /// SDK 4.1.0: a pending build's lease, asked in the background in a window between takes after the
    /// app's open opened the build in use with no request for it; kept for the trial at the next open. One at a time per
    /// build, never while its hold runs, its attempts on its own row (44.6).
    nonisolated func leaseLater(_ m: ModelManifest, id: ModelID, build: String, home: ModelManifest?) {
        guard let runtime = protected(), !store.trialHeld(id, build: build),
              laterLeases.withLock({ $0.insert(build).inserted }) else { return }
        let later = laterLeases
        Task.detached(priority: .utility) {
            defer { later.withLock { _ = $0.remove(build) } }
            _ = try? await runtime.underLease(of: m, home: home, takeWait: nil) { (_: LeaseRecord) async throws(RecognizerError) -> Bool in true }
        }
    }
    private nonisolated let laterLeases = Locked<Set<String>>([])

    /// What a download from the folder an earlier lease answer named came to while its lease was asked beside it.
    enum BesideLease: Sendable {
        case installed(InstallReport)
        /// The answer named another folder: the download stopped (its bytes kept) to go on from there.
        case moved(URL)
        /// The lease failed (a refusal, an answer without an acceptable folder, no answer): the download stopped, its
        /// bytes kept (38.6: their folder was named by an earlier answer).
        case failed(RecognizerError)
        /// The download ended before the answer decided (its own failure, the caller's cancel).
        case downloadFailed(RecognizerError)
    }

    /// SDK 4.0.5 (38.5 item 2): `work` (the download from `base`) runs while `lease` is asked; an answer that names another
    /// folder, or a failure of the lease, ends it at once (a cancel: what it wrote stays).
    static func leaseBeside(_ lease: Task<Result<LeaseRecord, RecognizerError>, Never>, base: URL,
                            _ work: @escaping @Sendable () async throws(RecognizerError) -> InstallReport) async -> BesideLease {
        let install = Task { () async -> Result<InstallReport, RecognizerError> in
            do throws(RecognizerError) { return .success(try await work()) } catch { return .failure(error) }
        }
        let verdict = Locked<BesideLease?>(nil)
        let watch = Task {
            switch await lease.value {
            case .success(let r):
                guard let named = ProtectedRuntime.acceptedBase(r.base.flatMap { URL(string: $0) }) else {
                    verdict.withLock { $0 = .failed(.serverRejected(status: 200, code: "invalid_response", message: "the lease answer names no model folder")) }
                    install.cancel()
                    return
                }
                if named.absoluteString != base.absoluteString {
                    verdict.withLock { $0 = .moved(named) }
                    install.cancel()
                }
            case .failure(let e):
                verdict.withLock { $0 = .failed(e) }
                install.cancel()
            }
        }
        let result = await withTaskCancellationHandler { await install.value } onCancel: { install.cancel() }
        // the verdict is set before the install is cancelled for it
        if let v = verdict.withLock({ $0 }) { return v }
        watch.cancel()
        switch result {
        case .success(let r):
            // every file may have been in already, so nothing waited for the answer (`beforeInstall`): it still decides
            switch await lease.value {
            case .success(let named):
                guard ProtectedRuntime.acceptedBase(named.base.flatMap { URL(string: $0) }) != nil else {
                    return .failed(.serverRejected(status: 200, code: "invalid_response", message: "the lease answer names no model folder"))
                }
                return .installed(r)
            case .failure(let e):
                return .failed(e)
            }
        case .failure(let e):
            return .downloadFailed(e)
        }
    }

    /// Where a build's files are fetched: only the model folder its lease answer names (18.4.5),
    /// https and Quran Lab's own hosts (`ProtectedRuntime.acceptedBase`). Never the config, never the manifest's host:
    /// an answer without an acceptable base installs nothing. The lease comes first (18.4.1): without the build key
    /// the Core installs nothing, so no ciphertext is fetched that could not be installed. SDK 4.1.0: never an update's
    ///.
    static func leasedSource(_ client: CDNClient, _ runtime: ProtectedRuntime, _ manifest: ModelManifest, id: ModelID,
                             revision: String) async throws(RecognizerError) -> CDNFileSource {
        let lease = try await runtime.ensureLease(manifest)
        guard let base = ProtectedRuntime.acceptedBase(lease.base.flatMap { URL(string: $0) }) else {
            throw .serverRejected(status: 200, code: "invalid_response", message: "the lease answer names no model folder")
        }
        return client.source(id, revision: revision, base: base)
    }
}
