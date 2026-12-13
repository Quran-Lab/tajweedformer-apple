@preconcurrency import AVFoundation
import Foundation
import os
import QuranLabCore
#if canImport(UIKit) && !os(watchOS)
import UIKit
#endif

/// Something a rate adapter feeds converted buffers to, in order, without waiting (it must not queue them without a
/// bound).
protocol AudioBufferSink: Sendable {
    func enqueue(_ buffer: AVAudioPCMBuffer) throws(RecognizerError)
}

/// The engine behind a Model's Sessions (SDK 3.0.0: internal; the public types are `TajweedModel` and
/// `TajweedSession`): streams a take, keeps the selected heads, and decodes them. Inference only: nothing here
/// compares a take with a text.
///
///     let r = try TajweedRecognizer(model: folder)                    // a verified model folder
///     try await r.startTake()
///     let chunks = try await r.append(samples, sampleRate: 48_000)    // each chunk's selected heads (raw layer)
///     try await r.finish()
///     let heard = await r.decoded()                                   // decoded layer: tokens, margins, confidence
///
/// Backends, CPU first: the exact CPU engine serves from the first take, always. With `.automatic` (the default)
/// the Neural Engine is promoted in the background (`AcceleratorController`: its files downloaded after the first
/// session, compiled, warmed, golden-tested on raw outputs against the CPU engine with the model folder's self-test
/// set); once it is ready (`acceleratorState == .ready`), takes from the next one on run on it, and (SDK 4.0.5, contract
/// section 30) a take running on the CPU engine then may move to it at a pause, after its state was rebuilt from the
/// take's audio and checked beside the CPU engine (`liveCheck`, SDK 4.0.5). A chunk that fails on
/// the Neural Engine (an exception, a NaN or inf, a head out of range, a missed deadline) switches the take to the CPU
/// engine at that chunk: the take's recent audio is replayed through it, the chunks already handed out stay, the take
/// continues, and the app gets no error (`activeBackend` and `fallbackReason` say what happened). Chunks that hear
/// nothing in audio with energy (normal in a long madd or a held vowel) are checked against the CPU engine off the
/// audio path; only a confirmed disagreement switches, and the chunk stream then hands out the CPU's chunks again
/// from the first one in question (the same `index`). What happens to the build depends on the cause
/// (`AcceleratorController.failedOver`).
///
/// The context: the caller's choice, else the signed config's `inference.context` when the model has it, else the
/// manifest's default.
actor TajweedRecognizer {
    enum Backend: String, Sendable {
        /// The exact CPU engine first; the Neural Engine once it is promoted (downloaded, compiled, golden-tested).
        case automatic
        /// Tests and measurements only: the Neural Engine at once, without the pipeline; throws where it cannot load
        /// (the build must be in the folder). A CPU-only context (`ModelContexts`) stays on the exact CPU engine.
        case neuralEngine
        /// The exact CPU engine only.
        case exact
    }

    let model: ModelFolder
    /// The context running.
    nonisolated let context: String
    /// The heads handed out per chunk.
    nonisolated let selection: HeadSelection
    /// The CoreML build this recognizer fetches, promotes and runs: the fp16 one (`coreml`), or the compact one
    /// (`coreml-compact`) when the app named it. The other build is never tried in its place, also not after this one
    /// was demoted.
    nonisolated let compact: Bool
    /// That build's key, as the manifest, the promotion's record and the Backend name it.
    nonisolated var buildKey: String { compact ? "coreml-compact" : "coreml" }
    private(set) var activeBackend: ActiveBackend?
    /// Why the recognizer is on the CPU engine although the Neural Engine was possible, when it is.
    private(set) var fallbackReason: FallbackReason?
    private(set) var fallbackDetail: String?
    /// The switch to the CPU engine in the current (or last) take, when there was one.
    var lastFailover: TakeRunner.Failover?

    private let requested: Backend
    private var runner: TakeRunner?
    private nonisolated let controllerBox = Locked<AcceleratorController?>(nil)
    /// The model as the pipeline sees it (the accelerator's files counted once its download verified them).
    private nonisolated let acceleratorModel: Locked<ModelFolder>
    private var forced: AcceleratorExecutor?
    private var leased = false
    private var fixedState: AcceleratorState = .cpu
    private var pipelineStarted = false
    private let registryID = UUID()
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    private var converter: SampleRateConverter?
    private var delivered = 0
    /// Chunks handed out at least once in this take (above `delivered` after a re-delivery).
    private var handedOut = 0
    /// The current take's id (deadline misses are counted per session).
    private var takeID = ""
    var take = HeadsBuffer()
    var takeChunkFrames: [Int] = []
    /// Each chunk's speech frames and the learner's local hour when it arrived (17.8 `hour_speech_s`).
    private var takeChunkSpeech: [(hour: Int, frames: Int)] = []
    private var takeAudioSeconds = 0.0
    /// The take's input audio in whole milliseconds: floor(1000 * samples / rate), per input rate of the take.
    private var takeAudioMs = 0
    /// Whether the take that ended last had any audio: a take without one sample records nothing in the telemetry.
    private(set) var lastTakeHadAudio = false
    private var takeSamples: [Int: Int] = [:]
    private var takeOpen = false
    /// Counts takes: the golden test stops when a take ran between two of its steps.
    private var takeGeneration = 0
    /// This take in the process's sharing recorder (2.0.3: the recording outlives the take, so that the next take in a
    /// row continues it; `Contributions.recorder`).
    private var shareTake: Int?
    private var activity: SessionActivity?
    private var stream: AsyncStream<RawChunk>.Continuation?
    private let created = Date()
    private static let firstSessionOfLaunch = Locked(true)

    // live promotion
    /// The device's conditions for the start rule (`env.conditions`), fetched off the audio path, at most every
    /// `liveConditionsEvery` seconds while a take on the CPU engine may move.
    private var liveConditions: (at: Date, value: PromotionConditions)?
    private var liveConditionsFetching = false
    static let liveConditionsEvery: TimeInterval = 5
    /// What the take's Session says for the start rule: whether the app asked it to finish, the length of its source
    /// (`listen(from:)`), seconds, and when the piece in hand was taken from its source.
    private var takeLive = LiveInputs()
    /// The take's decide was made (at its first piece), and what it was last told: the conditions, the build ready.
    private var liveBegun = false
    private var liveFedDevice: LiveRules.Device?
    private var liveFedReady = false
    /// The first accelerator chunk of a live swap in the last `append`, for the Session's step.
    private var liveSwapNoted: Int?
    /// The take's recited journal, closed at a live swap (30.5): its units in the journal, decided when the take ends.
    private var swapRecited: (take: UInt64, host: CoreHost)?
    /// A take that ended at a chunk (`finish(atChunk:)`): the chunks after it are not the take's.
    private var takeEndChunk: Int?
    /// Tests: `flags.live_promotion` in place of the signed config's.
    static let liveFlagOverride = Locked<(@Sendable () -> JSONValue?)?>(nil)

    struct LiveInputs: Sendable, Equatable {
        var finishing = false
        var sourceSeconds: Double?
        /// The source is read as fast as possible (a clip at `.fast` pace, audio pushed ahead of real time): never late.
        var fast = false
        /// When the piece's audio was taken from its source (`TakeRunner.liveClock`'s ms); nil: read as fast as
        /// possible.
        var takenAtMs: Int?
    }

    /// - Parameters:
    ///   - context: the context to run; nil takes the config's, else the manifest's default.
    ///   - heads: the heads handed out per chunk (`.default`, `.all`, or a set).
    ///   - backend: `.automatic` (CPU first, then the Neural Engine once promoted) or `.exact`.
    ///   - compact: the CoreML build `.automatic` promotes: true the compact one (a Session that names it), false the
    ///     fp16 one; nil, when no build is named, the fp16 one (see `unnamedBuildIsCompact`).
    init(model: ModelFolder, context: String? = nil, backend: Backend = .automatic,
         heads: HeadSelection = .default, compact: Bool? = nil) throws(RecognizerError) {
        self.model = model
        self.requested = backend
        acceleratorModel = Locked(model)
        let ctx = try RemoteConfig.context(app: context, config: QuranLab.cloud?.currentConfig, contexts: model.manifest.contexts,
                                           defaultContext: model.manifest.defaultContext)
        self.context = ctx
        let build = compact ?? Self.unnamedBuildIsCompact(model: model, context: ctx)
        self.compact = build
        guard model.isUsable(context: ctx) else {
            throw .modelMissing("the CPU files of \(ctx) are not in the model folder (ModelFolder.load(context:) fetches them)")
        }
        self.selection = heads
        // a build promoted in an earlier launch is loaded and warmed now, in the background, so the first session
        // normally starts on it (it never waits for it); nothing else starts before a session
        if Self.promotedEarlier(model: model, context: ctx, requested: backend, compact: build) {
            Task.detached(priority: .utility) { [weak self] in await self?.warmPromoted() }
        }
    }

    /// Whether a recognizer runs the compact build when the app names no build. It does not: the build is the fp16
    /// one, as in 2.x. One case apart, also as in 2.x: a folder that holds only the compact build, where no build can
    /// be downloaded (a folder the app opened itself, or an install that may not fetch CoreML files), runs that one.
    static func unnamedBuildIsCompact(model: ModelFolder, context: String) -> Bool {
        let downloadable = QuranLab.cloud.map { $0.updater.coreML } ?? false
        guard !downloadable else { return false }
        return model.coreML(context: context, compact: false) == nil && model.coreML(context: context, compact: true) != nil
    }
    /// Whether this model, context and device have a build promoted in an earlier launch (the persisted verdict).
    static func promotedEarlier(model: ModelFolder, context: String, requested: Backend, compact: Bool = false) -> Bool {
        guard requested == .automatic, mayUseAccelerator(requested: requested, context: context), DownloadProfile.osRunsCoreML,
              model.coreML(context: context, compact: compact) != nil else { return false }
        let key = AcceleratorController.key(revision: model.identity, context: context, build: compact ? "coreml-compact" : "coreml",
                                            program: AcceleratorController.programKey(model.manifest, context: context, compact: compact))
        let store = PromotionStore(dir: QuranLab.configuration.storageDirectory.appendingPathComponent("accelerator"))
        return store.record(key)?.status == .ready
    }

    /// The take runner and the promotion, without opening the CPU engine (a take that runs on the CPU opens it).
    private func warmPromoted() {
        makeRunner()
        try? setUpAccelerator()
    }

    deinit { AcceleratorRegistry.remove(registryID) }

    /// Tests only: a CPU engine in place of the exact engine (given the context), and the promotion's stages in place
    /// of the CoreML ones, so the recognizer's order and failover run without the model.
    // (untyped throws: a typed-throws function type as a generic argument needs iOS 18 / macOS 15 at run time)
    static let cpuEngineOverride = Locked<(@Sendable (String) throws -> any CPUStreamEngine)?>(nil)
    static let stagesOverride = Locked<(@Sendable (TajweedRecognizer) -> AcceleratorController.Stages)?>(nil)

    // MARK: backends

    /// The telemetry cohort of this recognizer now: the model version and build, the context, the backend that runs.
    var cohort: TelemetryCohort {
        TelemetryCohort(revision: model.version, build: model.build, context: context, backend: (activeBackend ?? .exact).telemetryName)
    }

    /// The Core's exact CPU engine when it is open (it is closed while an accelerator serves a take).
    var exact: CoreStreamEngine? { runner?.cpu as? CoreStreamEngine }

    /// Where the Neural Engine stands.
    var acceleratorState: AcceleratorState { controllerBox.withLock { $0 }?.state ?? fixedState }

    /// Every change of the Neural Engine's state, starting with the current one (`.cpu` alone when no accelerator
    /// applies).
    nonisolated func acceleratorStates() -> AsyncStream<AcceleratorState> {
        if let c = controllerBox.withLock({ $0 }) { return c.states() }
        let (s, c) = AsyncStream<AcceleratorState>.makeStream(bufferingPolicy: .bufferingNewest(1))
        c.yield(.cpu)
        c.finish()
        return s
    }

    /// Starts the promotion now if it has not started, and waits until the Neural Engine is ready or will not be (up to
    /// `timeout`); true when the next take will run on it.
    func awaitReady(timeout: TimeInterval) async -> Bool {
        guard let c = controllerBox.withLock({ $0 }) else { return forced != nil }
        if c.state != .ready { startPipeline(priority: .utility) }
        // give the run a moment to leave .cpu
        for _ in 0..<50 where c.state == .cpu && c.record?.status != .failed {
            if c.isRunning { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return await c.awaitReady(timeout: timeout)
    }

    /// What the golden test found for this model revision, OS build and device, once it ran.
    var acceleratorSelfTest: AcceleratorSelfTest? { controllerBox.withLock { $0 }?.lastSelfTest }

    /// The controller of the Neural Engine's promotion (nil where it does not apply).
    var acceleratorController: AcceleratorController? { controllerBox.withLock { $0 } }

    /// Builds the CPU engine now (otherwise the first `startTake` does), and sets up the Neural Engine's promotion where
    /// it applies.
    func prepare() throws(RecognizerError) {
        let t0 = Date()
        let opened = runner?.cpu == nil
        try makeRunner().ensureCPU()
        if opened {
            QuranLab.record(.modelLoaded(revision: model.version, milliseconds: Date().timeIntervalSince(t0) * 1000, cohort: cohort))
        }
        try setUpAccelerator()
    }

    /// The chunk of a context, ms (`c<frames>_l<left>`, frames of 20 ms): 320 at c16_l64.
    static func chunkMs(context: String) -> Int {
        let parts = String(context.dropFirst()).components(separatedBy: "_l")
        return (parts.first.flatMap { Int($0) } ?? 16) * 20
    }

    /// The take runner; the CPU engine is opened by the first take that needs it.
    @discardableResult
    private func makeRunner() -> TakeRunner {
        if let runner { return runner }
        let ctx = context
        let folder = model
        // only the heads this recognizer hands out or keeps (log_probs and conf for the decoded layer, the timing
        // head for speech and silence)
        let mask = HeadSelection(selection.heads.union(HeadID.kept)).engineMask
        let override = Self.cpuEngineOverride.withLock { $0 }
        let open = { () throws(RecognizerError) -> any CPUStreamEngine in
            if let override {
                do { return try override(ctx) } catch { throw (error as? RecognizerError) ?? .engineFailed(code: Int(QLC_E_ENGINE), message: "\(error)") }
            }
            // SDK 4.0: the Core opens the model from this folder's device forms and the lease it holds; the SDK
            // reads no model file
            guard let runtime = ProtectedRuntime.current.withLock({ $0 }) else {
                throw RecognizerError.offline("needs_connection: no Client holds a lease for this model")
            }
            let e = try runtime.openEngine(folder, context: ctx)
            e.setHeads(mask)
            return e
        }
        let r = TakeRunner(chunkMs: Self.chunkMs(context: ctx), openCPU: open)
        runner = r
        activeBackend = .exact
        return r
    }

    private var acceleratorSetUp = false

    /// Sets up the Neural Engine's promotion where it applies (once).
    private func setUpAccelerator() throws(RecognizerError) {
        guard !acceleratorSetUp else { return }
        acceleratorSetUp = true
        let ctx = context
        // SDK 4.1.1: the app turned the accelerator off (`TajweedClientOptions.accelerator`): no promotion at all, so no
        // download, compile or self-test, and no build prepared earlier is loaded (takes lease one through the
        // controller only, which is never made here). The install's profile has no CoreML files either (`neuralEngine`)
        guard Self.acceleratorOn else {
            if requested == .neuralEngine { throw .neuralEngineUnavailable("the app turned the accelerator off (TajweedClientOptions.accelerator)") }
            return
        }
        // SDK 4.0.5 (developer report, item 2): a `.cpu` engine (`.exact`) still runs the default build's promotion in
        // the background, so a later Session of `.auto` finds it promoted; its own takes stay on the CPU engine
        // (`startTake` leases a build for `.automatic` only), and it never loads a build it will not use
        guard Self.setsUpPromotion(requested: requested, context: ctx) else { return }
        guard DownloadProfile.osRunsCoreML else {
            // SDK 4.0: no accelerator here (the Simulator, a Core that does not open accelerator programs, an OS
            // before iOS 18 / macOS 15). The CPU engine runs; nothing is attempted, so no promotion incident is
            // reported (the server saw many from simulators).
            if requested == .neuralEngine { throw .neuralEngineUnavailable("no accelerator in this process (AcceleratorGate)") }
            return
        }
        let downloadable = QuranLab.cloud.map { $0.updater.coreML } ?? false
        // this recognizer's build, when it is on disk. The other build is not tried in its place: a device gets the
        // fp16 build, and the compact one only when an app names it
        let present = model.coreML(context: ctx, compact: compact)
        if requested == .neuralEngine {
            // debug builds: a build in the folder at once, without the pipeline; the Core prepares it (R2)
            guard model.coreML(context: ctx) != nil else {
                throw .neuralEngineUnavailable(model.coreMLProblem ?? "the folder has no CoreML package for \(ctx)")
            }
            guard let runtime = ProtectedRuntime.current.withLock({ $0 }) else {
                throw .neuralEngineUnavailable("no Client holds a lease for this model")
            }
            forced = AcceleratorExecutor(try runtime.prepareAccelerator(model, context: ctx, compact: compact))
            return
        }
        // the promotion applies when the folder has the build, or lists it and this install may download it
        let listed = !DownloadProfile(context: ctx, coreML: true, compact: compact).appleFiles(model.manifest).isEmpty
        guard present != nil || (downloadable && listed) else {
            if let p = model.coreMLProblem {
                fixedState = .disabled(p)
                noteFallback(.modelLoad, p)
            }
            return
        }
        let identity = model.identity
        let version = model.version
        let cohortNow = cohort
        let env = AcceleratorController.Environment(
            revision: identity, version: version, context: ctx, build: buildKey,
            program: AcceleratorController.programKey(model.manifest, context: ctx, compact: compact),
            storage: QuranLab.configuration.storageDirectory.appendingPathComponent("accelerator"),
            denied: { QuranLab.cloud?.acceleratorDenied(revision: version.isEmpty ? identity : version) },
            acceleratorAllowed: { ProtectedRuntime.current.withLock { $0 }?.acceleratorAllowed() },
            minSpeedup: { QuranLab.cloud?.currentConfig?.flags.accel_min_speedup },
            record: { QuranLab.record($0) },
            // kept on the device even without a Quran Lab client (sent once one is configured with a key)
            incident: { QuranLab.reportIncident($0) },
            cohort: { cohortNow })
        let controller = AcceleratorController.shared(env)
        controllerBox.withLock { $0 = controller }
        if case .disabled(let why) = controller.state { fallbackReason = .modelLoad; fallbackDetail = why }
        #if canImport(UIKit) && !os(watchOS)
        NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil) { [weak controller] _ in
            controller?.memoryWarning()
        }
        #endif
        AcceleratorRegistry.add(registryID) { [weak self] in await self?.runPipeline() }
        // 21.6 item 2: at every lease the Core accepts, a key a lease without accelerator programs held goes on
        AcceleratorRegistry.watchLease(registryID) { [weak self] in await self?.leaseAccepted() }
        if controller.record?.status == .ready {
            // promoted in an earlier launch: load and warm it now, so the first session normally starts on it (not for
            // a `.cpu` engine, whose takes never run on it)
            if Self.loadsPromotedBuild(requested: requested) { startPipeline(priority: .utility) }
        } else if controller.record != nil {
            // a key seen in an earlier launch: at launch, at low priority (the CPU engine serves until it is warm)
            startPipeline(priority: .background)
        } else {
            // a first run: after the first session ends, or after a short idle delay, whichever comes first
            let delay = PromotionPolicy.idleStartDelay
            Task.detached(priority: .background) { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1e9))
                await self?.idleDelayPassed()
            }
        }
    }

    /// SDK 4.0.5: a `.cpu` engine, which promotes the default build and never runs a take on it.
    private var promoteOnly: Bool { requested == .exact }
    var isCPUOnlyEngine: Bool { requested == .exact }

    /// The Neural Engine's controller, read without the actor (the Model keeps it warm across an options change).
    nonisolated var acceleratorControllerNow: AcceleratorController? { controllerBox.withLock { $0 } }

    /// SDK 4.0.5: whether an engine sets up the Neural Engine's promotion: an `.automatic` one as before, and a `.cpu`
    /// one (`.exact`) too, for the default build (never for a CPU-only context).
    /// SDK 4.1.1: the app's `TajweedClientOptions.accelerator` (the configuration's `neuralEngine`). False: no engine of
    /// this process prepares, loads or runs a Neural Engine build.
    static var acceleratorOn: Bool { QuranLab.configuration.options.neuralEngine }

    static func setsUpPromotion(requested: Backend, context: String) -> Bool {
        requested == .exact ? !ModelContexts.isCPUOnly(context) : mayUseAccelerator(requested: requested, context: context)
    }

    /// SDK 4.0.5: whether an engine loads and warms a build promoted earlier: not a `.cpu` one, whose takes never run on it.
    static func loadsPromotedBuild(requested: Backend) -> Bool { requested != .exact }

    /// Whether the Neural Engine is considered at all. Never for a CPU-only context, even when it is asked for.
    static func mayUseAccelerator(requested: Backend, context: String) -> Bool {
        requested != .exact && !ModelContexts.isCPUOnly(context)
    }

    /// `TajweedModel.prepareAccelerator` (4.0.0, as Apple 3.1.5): the promotion now, at the app's priority, not after the idle delay;
    /// with `again`, this device's verdict on the build is forgotten first. Waits until the build is promoted, loaded
    /// and warm, or the pipeline stops (failed, waiting for conditions or a backoff), or `timeout` seconds pass; the
    /// pipeline goes on in the background after a timeout. Returns the Backend of the next take.
    func prepareAcceleratorNow(again: Bool, timeout: Double) async -> TajweedBackend {
        try? setUpAccelerator()
        guard let c = controllerBox.withLock({ $0 }) else { return backendNext }
        if again { c.forget() }
        pipelineStarted = true
        let start = Date()
        let run = Task.detached(priority: .userInitiated) { [weak self] in await self?.runPipeline() }
        await withTaskGroup(of: Void.self) { g in
            g.addTask { await run.value }
            g.addTask { try? await Task.sleep(nanoseconds: UInt64(max(0, timeout) * 1e9)) }
            _ = await g.next()
            g.cancelAll()
        }
        // a run already under way (the launch's own) is waited for by its state
        let left = timeout - Date().timeIntervalSince(start)
        if left > 0, c.state == .preparing { _ = await c.awaitReady(timeout: left) }
        return backendNext
    }

    /// A lease was accepted (21.6 item 2): when it was the lease that held this key (or the deny list), the pipeline
    /// runs again, which asks the lease first: a key never tried starts its attempt, an attempt goes on where it stood,
    /// a promoted key loads its build again (no golden test). A key nothing held is left to its own triggers.
    func leaseAccepted() {
        guard let c = controllerBox.withLock({ $0 }), c.record?.denied == true else { return }
        startPipeline(priority: .utility)
    }

    private func idleDelayPassed() {
        // a session running now starts the pipeline when it ends
        guard !pipelineStarted, !takeOpen else { return }
        startPipeline(priority: .background)
    }

    /// Runs the pipeline in the background (it returns at once when it is running, ready, failed or waiting).
    private func startPipeline(priority: TaskPriority) {
        guard controllerBox.withLock({ $0 }) != nil else { return }
        pipelineStarted = true
        Task.detached(priority: priority) { [weak self] in await self?.runPipeline() }
    }

    func runPipeline() async {
        guard let c = controllerBox.withLock({ $0 }) else { return }
        await c.run(Self.stagesOverride.withLock { $0 }.map { $0(self) } ?? makeStages())
    }

    private func noteFallback(_ r: FallbackReason, _ detail: String) {
        fallbackReason = r
        fallbackDetail = detail
        QuranLab.record(.fallback(r, cohort: cohort))
    }

    /// Waits until no take is open.
    private func idle() async {
        while takeOpen { await withCheckedContinuation { idleWaiters.append($0) } }
    }

    private func isTakeOpen() -> Bool { takeOpen }

    // MARK: the pipeline's stages

    /// The work of each stage for this recognizer's model and context.
    nonisolated func makeStages() -> AcceleratorController.Stages {
        let ctx = context
        let box = acceleratorModel
        let compact = self.compact
        return AcceleratorController.Stages(
            download: { () async throws(PromotionFailure) -> Void in
                let m = box.withLock { $0 }
                // this recognizer's build and no other
                if m.coreML(context: ctx, compact: compact) != nil { return }
                guard let cloud = QuranLab.cloud else { throw PromotionFailure(.network, "no Quran Lab cloud to download the CoreML build from") }
                // R2: the accelerator build (110 to 167 MB) only when the lease in force allows accelerator programs
                // (flags bit 3, qlc_accel_allowed). The controller asks before the attempt (21.6); a lease that changed
                // since is not a failure either. Tried before (4.0.1): this was a counted failure of the download stage,
                // so after the backoff list the key was `failed`, also once a later lease allowed programs
                if ProtectedRuntime.current.withLock({ $0 })?.acceleratorAllowed() == false {
                    var f = PromotionFailure(.denylist, "the lease in force does not allow accelerator programs")
                    f.leaseNoAccel = true
                    throw f
                }
                let updated = try await Self.downloadAccelerator(m, context: ctx, compact: compact) {
                    (folder: ModelFolder) async throws(RecognizerError) -> Void in
                    _ = try await cloud.updater.installAccelerator(folder, context: ctx, compact: compact)
                }
                box.withLock { $0 = updated }
            },
            compile: { () async throws(PromotionFailure) -> UncheckedBox<any AcceleratorBackend> in
                let m = box.withLock { $0 }
                guard m.coreML(context: ctx, compact: compact) != nil else { throw PromotionFailure(.compileError, "no CoreML build for \(ctx)") }
                // R2: the Core decrypts the program into its memory and hands it to Core ML itself (qlc_accel_prepare,
                // the dispatch folder for the short-lived file of a build without the specification); the backend is a
                // stream on it. Seconds long, so off the cooperative pool.
                return try await Self.prepare(m, context: ctx, compact: compact)
            },
            warmup: { (b: UncheckedBox<any AcceleratorBackend>) async throws(PromotionFailure) -> Void in
                let m = box.withLock { $0 }
                try Self.warmUp(b.value, model: m, context: ctx)
            },
            golden: { [weak self] (b: UncheckedBox<any AcceleratorBackend>) async -> AcceleratorController.GoldenOutcome in
                guard let self else { return .aborted }
                return await self.golden(b)
            },
            sessionActive: { [weak self] () async -> Bool in await self?.isTakeOpen() ?? false },
            waitIdle: { [weak self] () async -> Void in
                await self?.idle()
                // let a session that is about to start get the CPU engine first
                try? await Task.sleep(nanoseconds: 200_000_000)
            },
            fingerprint: { () -> String? in Self.programFingerprint(box.withLock { $0 }, context: ctx, compact: compact) })
    }

    /// The compile (and the load of a key promoted earlier): `ProtectedRuntime.prepareAccelerator` on a queue of its
    /// own. A timeout of the pipeline leaves it running; the model's close waits for it, or it closes the model itself
    /// when it ends.
    /// SDK 4.1.0: a prepare the Core refused for the lease it holds, another build's (`CoreFailure.isOtherBuildsLease`),
    /// leases this build again and runs once more, as `ProtectedRuntime.asyncOpen`.
    static func prepare(_ m: ModelFolder, context: String, compact: Bool) async throws(PromotionFailure) -> UncheckedBox<any AcceleratorBackend> {
        guard let runtime = ProtectedRuntime.current.withLock({ $0 }) else { throw PromotionFailure(.loadError, "no Client holds a lease for this model") }
        var r = await prepareOnce(runtime, m, context: context, compact: compact)
        if case .failure(let e) = r, CoreFailure.isOtherBuildsLease(e) {
            do throws(RecognizerError) { _ = try await runtime.leaseAgain(m.manifest, refusal: e) } catch { throw prepareFailure(error) }
            r = await prepareOnce(runtime, m, context: context, compact: compact)
        }
        switch r {
        case .success(let b): return b
        case .failure(let e): throw prepareFailure(e)
        }
    }

    private static func prepareOnce(_ runtime: ProtectedRuntime, _ m: ModelFolder, context: String,
                                    compact: Bool) async -> Result<UncheckedBox<any AcceleratorBackend>, RecognizerError> {
        await withCheckedContinuation { (c: CheckedContinuation<Result<UncheckedBox<any AcceleratorBackend>, RecognizerError>, Never>) in
            DispatchQueue.global(qos: .utility).async {
                do throws(RecognizerError) {
                    let b = try runtime.prepareAccelerator(m, context: context, compact: compact)
                    debugLog("the Core prepared the accelerator program: \(b.name)")
                    c.resume(returning: .success(UncheckedBox(b as any AcceleratorBackend)))
                } catch {
                    c.resume(returning: .failure(error))
                }
            }
        }
    }

    /// Why the Core left this device on the CPU engine, as the promotion records it.
    static func prepareFailure(_ e: RecognizerError) -> PromotionFailure {
        // 21.6: the Core refused the prepare or the load for the lease in force (QLC_E_LEASE, QLC_D_LEASE_NO_ACCEL)
        if case .neuralEngineUnavailable(let why) = e, why.hasPrefix(CoreFailure.leaseNoAccelText) {
            var f = PromotionFailure(.loadError, why)
            f.leaseNoAccel = true
            return f
        }
        // SDK 4.0.5: the Core busy with another model, take or prepare: not now, not a failure (4.0.1 and 4.0.2 counted
        // these as compile_error, "qlc_model_open: a model of this Core is open")
        if CoreFailure.isBusy(e) {
            var f = PromotionFailure(.compileError, "\(e)")
            f.notNow = true
            return f
        }
        switch e {
        case .offline: return PromotionFailure(.network, "\(e)")
        case .storageFailed, .insufficientStorage: return PromotionFailure(.storage, "\(e)")
        case .checksumMismatch, .manifestInvalid: return PromotionFailure(.verify, "\(e)")
        default: return PromotionFailure(.compileError, "\(e)")
        }
    }

    /// The digest of the build's whole program on disk (`AcceleratorController.programDigest`: every file the Core's
    /// prepare loads, by the manifest's SHA-256s, checked when the folder was opened or the install verified it), or
    /// "gone".
    static func programFingerprint(_ m: ModelFolder, context: String, compact: Bool = false) -> String {
        guard m.coreML(context: context, compact: compact) != nil else { return "gone" }
        return AcceleratorController.programDigest(files: m.manifest.files, context: context, compact: compact) ?? "gone"
    }

    /// Debug builds only: a line for the developer (os.Logger, notice).
    static func debugLog(_ line: String) {
        #if DEBUG
        Logger(subsystem: "ai.quranlab.sdk", category: "accelerator").notice("\(line, privacy: .public)")
        #endif
    }

    /// The download stage once it has found the build is not usable in `m`: `install` brings the build's files, then
    /// the build is judged by the files now on disk (`ModelFolder.rechecked`), never by what `m` found before the
    /// download (SDK 3.1.5). A build that still does not verify is a `verify` failure, and its unencrypted files that
    /// do not match are deleted at once, so the next attempt downloads them again.
    static func downloadAccelerator(_ m: ModelFolder, context: String, compact: Bool,
                                    install: (ModelFolder) async throws(RecognizerError) -> Void) async throws(PromotionFailure) -> ModelFolder {
        do throws(RecognizerError) { try await install(m) } catch { throw downloadFailure(error) }
        let updated: ModelFolder
        do throws(RecognizerError) { updated = try m.rechecked() } catch { throw PromotionFailure(.verify, "\(error)") }
        guard updated.coreML(context: context, compact: compact) != nil else {
            for f in m.manifest.files where DownloadProfile.appleRoles.contains(f.role) && !f.isEncrypted
                && !updated.verifiedFiles.contains(f.localPath) {
                try? FileManager.default.removeItem(at: m.directory.appendingPathComponent(f.localPath))
            }
            throw PromotionFailure(.verify, updated.coreMLProblem ?? "the downloaded CoreML build is not usable")
        }
        return updated
    }

    static func downloadFailure(_ e: RecognizerError) -> PromotionFailure {
        // SDK 4.1.0: a take held the model whose files the download installs (the install waits for the take's end, and
        // a take that began right after that wait is met here): not now, never a failure and no backoff; the files
        // downloaded stay. To 4.0.5 it was a `network` failure with its backoff of 1, 6 and 24 hours
        if CoreFailure.isBusy(e) || CoreFailure.isOtherBuildsLease(e) {
            var f = PromotionFailure(.other, "\(e)")
            f.notNow = true
            return f
        }
        switch e {
        case .offline: return PromotionFailure(.network, "\(e)")
        case .insufficientStorage, .storageFailed: return PromotionFailure(.storage, "\(e)")
        case .checksumMismatch, .signatureInvalid, .manifestInvalid: return PromotionFailure(.verify, "\(e)")
        default: return PromotionFailure(.other, "\(e)")
        }
    }

    /// The warm-up: one second of silence and the first self-test clip through the build, every chunk checked.
    static func warmUp(_ b: any AcceleratorBackend, model: ModelFolder, context: String) throws(PromotionFailure) {
        var clip: [Float] = []
        if model.verifiedFiles.contains("selftest/selftest.json"), let set = SelfTestSet.load(model.directory, context: context) {
            clip = set.clips.first?.samples ?? []
        } else if let c = try? SelfTestClips.load().clips.first {
            clip = c.samples
        }
        b.reset()
        defer { b.reset() }
        var out: [HeadsBuffer] = []
        do throws(RecognizerError) {
            out += try [Float](repeating: 0, count: 16_000).withBuffer { (p) throws(RecognizerError) in try b.push(p) }
            b.reset()
            out += try clip.withBuffer { (p) throws(RecognizerError) in try b.push(p) }
            out += try b.finish()
        } catch {
            let ns = b.lastError
            throw PromotionFailure(.loadError, "\(error)", errorDomain: ns?.domain, errorCode: ns.map { String($0.code) })
        }
        for c in out {
            if let bad = HeadsCheck.check(c) { throw PromotionFailure(.nonFinite, "warm-up: \(bad.1)") }
        }
    }

    /// The golden test, on raw outputs (SDK 3.0.0): every self-test clip through the build and through the CPU engine,
    /// the same streaming code a session uses (pieces of one chunk, then the flush), and the two runs' heads compared
    /// by `GoldenRaw`: token edits and log-prob distances per CTC head, the mean probability difference of the
    /// attribute heads, within the build's tolerance from the signed manifest (tokens only where it gives none). The
    /// CPU's tokens must equal the shipped expected tokens (else `cpu_mismatch`); any NaN, inf or head out of range is
    /// `non_finite`. Between pieces the actor is free: a take that starts stops the test (`aborted`, no failure).
    func golden(_ b: UncheckedBox<any AcceleratorBackend>) async -> AcceleratorController.GoldenOutcome {
        guard !takeOpen, let runner else { return .aborted }
        let generation = takeGeneration
        let m = acceleratorModel.withLock { $0 }
        let ctx = context
        let piece = runner.chunkSamples
        let exec = AcceleratorExecutor(b.value, label: "ai.quranlab.accelerator.golden")
        let acc = TakeRunner(chunkMs: runner.chunkMs, openCPU: { () throws(RecognizerError) -> any CPUStreamEngine in
            throw RecognizerError.neuralEngineUnavailable("no CPU engine in the golden test's accelerator run")
        })
        acc.failoverEnabled = false
        var accTimes: [Double] = [], cpuTimes: [Double] = []
        let set: SelfTestSet? = m.verifiedFiles.contains("selftest/selftest.json") && m.verifiedFiles.contains("selftest/expected_\(ctx).json")
            ? SelfTestSet.load(m.directory, context: ctx) : nil
        struct Clip { let id: String; let samples: [Float]; let planted: Bool; let expected: [Int]? }
        var clips: [Clip] = []
        if let set {
            clips = set.clips.map { Clip(id: $0.id, samples: $0.samples, planted: $0.planted, expected: set.expected[$0.id]) }
        } else if let bundled = try? SelfTestClips.load() {
            clips = bundled.clips.map { Clip(id: $0.name, samples: $0.samples, planted: false, expected: nil) }
        }
        guard !clips.isEmpty else { return .failed(PromotionFailure(.other, "no self-test clips")) }
        let tolerance = m.manifest.rawTolerance(build: buildKey)
        // the CPU run computes every head the test compares, whatever the Session selected; the selection is put
        // back when the test ends, before the next take
        let session = HeadSelection(selection.heads.union(HeadID.kept)).engineMask
        func restore() { (runner.cpu as? CoreStreamEngine)?.setHeads(session) }
        var results: [GoldenRaw.Clip] = []
        for c in clips {
            // the CPU engine
            let cpu: any CPUStreamEngine
            do throws(RecognizerError) { cpu = try runner.ensureCPU() } catch { return .failed(PromotionFailure(.other, "the CPU engine: \(error)")) }
            cpu.reset()
            (cpu as? CoreStreamEngine)?.setHeads(HeadSelection.all.engineMask)
            var cpuHeads = HeadsBuffer()
            var at = 0
            repeat {
                await Task.yield()
                if takeOpen || takeGeneration != generation { cpu.reset(); restore(); return .aborted }
                let s = Array(c.samples[at..<min(c.samples.count, at + piece)])
                let t0 = CFAbsoluteTimeGetCurrent()
                let out: [HeadsBuffer]
                do throws(RecognizerError) {
                    out = try s.withBuffer { (p) throws(RecognizerError) in try cpu.push(p) }
                } catch {
                    restore()
                    return .failed(PromotionFailure(.cpuMismatch, "\(c.id): the CPU engine failed: \(error)", clip: c.id))
                }
                if !out.isEmpty { cpuTimes += Array(repeating: (CFAbsoluteTimeGetCurrent() - t0) / Double(out.count), count: out.count) }
                for h in out { cpuHeads.append(h) }
                at += piece
            } while at < c.samples.count
            do throws(RecognizerError) { for h in try cpu.finish() { cpuHeads.append(h) } } catch {
                restore()
                return .failed(PromotionFailure(.cpuMismatch, "\(c.id): the CPU engine failed: \(error)", clip: c.id))
            }
            cpu.reset()
            restore()
            // the accelerator
            do throws(RecognizerError) { try acc.start(accelerator: exec) } catch { return .failed(PromotionFailure(.hang, "\(error)")) }
            guard acc.onAccelerator else { return .failed(PromotionFailure(.hang, "the accelerator was abandoned after a missed deadline")) }
            var accHeads = HeadsBuffer()
            at = 0
            do throws(RecognizerError) {
                repeat {
                    await Task.yield()
                    if takeOpen || takeGeneration != generation { return .aborted }
                    let s = Array(c.samples[at..<min(c.samples.count, at + piece)])
                    for h in try acc.push(s).chunks { accHeads.append(h) }
                    at += piece
                } while at < c.samples.count
                for h in try acc.finish().chunks { accHeads.append(h) }
            } catch {
                let cause = acc.detected?.cause
                let reason: PromotionReason = cause == .deadline ? .hang : (cause == .nonFinite || cause == .outOfRange) ? .nonFinite : .other
                let ns = b.value.lastError
                return .failed(PromotionFailure(reason, "\(c.id): \(acc.detected?.detail ?? "\(error)")", errorDomain: ns?.domain,
                                                errorCode: ns.map { String($0.code) }, clip: c.id))
            }
            // warm chunks only: each clip's first chunk is a take's first (cold) chunk
            accTimes += acc.takeWarmMs.map { $0 / 1000 }
            results.append(GoldenRaw.Clip(id: c.id, clean: !c.planted, expectedTokens: c.expected, cpu: GoldenRaw.heads(cpuHeads),
                                          accelerator: GoldenRaw.heads(accHeads)))
        }
        exec.reset(wait: true)
        return Self.goldenOutcome(results, tolerance: tolerance, accelerator: accTimes, cpu: cpuTimes, label: "\(buildKey) \(ctx)")
    }

    /// The golden stage's outcome for what the two engines gave on the self-test clips: judged by the build's
    /// tolerance from the signed manifest (`golden_raw_tolerance`: token edits, `lp_mean` and `lp_p99` per CTC head,
    /// `p_mean` for the attribute heads), and on identical tokens when the manifest gives the build none. Inside:
    /// passed, with the measures and the tolerance they were judged by. Outside: `golden_mismatch`, with the same
    /// and the measures that decided it.
    static func goldenOutcome(_ results: [GoldenRaw.Clip], tolerance: GoldenRawTolerance?, accelerator accTimes: [Double],
                              cpu cpuTimes: [Double], label: String) -> AcceleratorController.GoldenOutcome {
        let verdict = GoldenRaw.evaluate(results, tolerance: tolerance)
        if let reason = verdict.reason {
            let why = reason == .cpuMismatch
                ? "the CPU engine's tokens differ from the expected ones on \(verdict.cpuMismatchClip ?? "a clip")"
                : (tolerance == nil ? "the tokens differ from the CPU engine's (this build has no tolerance): "
                                    : "out of tolerance against the CPU engine: ") + verdict.failed.joined(separator: ", ")
            return .failed(PromotionFailure(reason, why, clip: verdict.cpuMismatchClip, divergence: verdict.divergence(tolerance: tolerance)))
        }
        if let edits = verdict.ctc["log_probs"].flatMap({ $0 })?.tokenEdits, edits > 0 {
            Self.debugLog("golden test passed within its tolerance: \(edits) token edits against the CPU engine")
        }
        // the measures are kept whatever decided the verdict: a build without a tolerance is judged on its tokens, and
        // its distances are what the next build's tolerance is set from
        let measures = verdict.divergence(tolerance: tolerance).bounded
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        if let line = try? encoder.encode(measures) {
            Self.debugLog("golden test measures, \(label): " + String(decoding: line, as: UTF8.self))
        }
        return .passed(accelerator: accTimes, cpu: cpuTimes, measures: measures)
    }
    // MARK: takes

    /// A new take (one recitation session): builds the CPU engine on first use, picks the backend (the Neural Engine
    /// when it is promoted and warm, else the CPU engine, which a live promotion may hand the take over from at a
    /// pause, contract section 30), resets every cache and the
    /// kept heads, and starts sharing the session's audio when the learner agreed to share (2.0.3: a take that starts
    /// within a few seconds of the previous one continues its shared recording).
    /// SDK 4.1.0: async, so the take before is decided first by suspending (`RecitedDecision.settle`).
    func startTake() async throws(RecognizerError) {
        // 44.7 item 2: a take that starts ends an update's window first, its lease put back. Before the take before is
        // decided, so nothing suspends between that decision and this take's begin (after it, another call of the
        // actor could run in between)
        if let runtime = ProtectedRuntime.current.withLock({ $0 }) { await runtime.endWindows(for: model.manifest) }
        #if DEBUG
        StagingHooks.takeStartSteps.withLock { $0.append("endWindows") }
        #endif
        // the take before, when it still waits for the app's report, is decided first (its search runs now, off this
        // actor): this take's begin takes the journal's one open place
        await RecitedDecision.settle()
        #if DEBUG
        StagingHooks.takeStartSteps.withLock { $0.append("settle") }
        #endif
        if takeOpen { endTake(completed: false) }
        let runner = makeRunner()
        try setUpAccelerator()
        takeGeneration += 1
        converter = nil
        take = HeadsBuffer()
        takeChunkFrames = []
        takeChunkSpeech = []
        delivered = 0
        handedOut = 0
        takeAudioSeconds = 0
        takeAudioMs = 0
        takeSamples = [:]
        lastFailover = nil
        takeLive = LiveInputs()
        liveBegun = false
        liveFedDevice = nil
        liveFedReady = false
        liveSwapNoted = nil
        takeEndChunk = nil
        takeID = UUID().uuidString
        var exec: AcceleratorExecutor?
        if let f = forced, !f.abandoned {
            exec = f
        } else if requested == .automatic, let c = controllerBox.withLock({ $0 }), let e = c.leaseForSession() {
            exec = e
            leased = true
        }
        runner.policy = failoverPolicy()
        do throws(RecognizerError) { try runner.start(accelerator: exec) } catch {
            endLease()
            throw error
        }
        // SDK 4.0.2: the take holds its model from here, not from its first push (an install in between closed it)
        runner.holdModel()
        if exec != nil && !runner.onAccelerator { endLease() }
        activeBackend = runner.onAccelerator ? .neuralEngine : .exact
        takeOpen = true
        recitedBegin()
        activity = SessionActivity()
        shareTake = Contributions.recorder.takeStarted(
            .init(revision: model.identity, version: model.version, backend: activeBackend ?? .exact,
                  weightsSHA256: model.manifest.files(role: "weights").first?.localSHA256))
        // the take is marked open (a kill counts it aborted at the next launch) at its first sample, not here: a take
        // that ends without audio records nothing
        QuranLab.cloud?.noteActivity()
    }

    /// The failover's numbers for this device: the limits from this key's warm chunk times, the CPU engine's chunk
    /// time and cold open (for the replay window), the caches' span of the context, and the build's golden tolerance
    /// (for a blank verification).
    private func failoverPolicy() -> TakeRunner.Policy {
        var p = TakeRunner.Policy()
        let c = controllerBox.withLock { $0 }
        if let l = c?.limits {
            p.deadlineMs = l.laterMs
            p.firstChunkMs = l.firstMs
            p.warmMs = l.warmMs
        }
        let m = acceleratorModel.withLock { $0 }
        // the build that runs: this recognizer's, or (a build forced in a debug build) the one in the folder
        let running = forced == nil ? buildKey : m.coreMLBuildKey(context: context)
        p.blankTokenTolerance = m.manifest.rawTolerance(build: running)?.heads["log_probs"]?.tokenEdits ?? 0
        if let m = c?.record?.cpuMedianMs, m > 0 { p.cpuChunkMs = m }
        if let o = runner?.lastOpenMs, o > 0 { p.cpuOpenMs = o }
        p.minReplayChunks = Self.cacheSpanChunks(context: context) + 1
        return p
    }

    /// Chunks that cover the streaming encoder's left context (`c<chunk>_l<left>`, frames of 20 ms): 4 at c16_l64
    /// (1.28 s of 320 ms chunks), 11 at c24_l256.
    static func cacheSpanChunks(context: String) -> Int {
        let parts = String(context.dropFirst()).components(separatedBy: "_l")
        guard parts.count == 2, let chunk = Int(parts[0]), let left = Int(parts[1]), chunk > 0 else { return 4 }
        return (left + chunk - 1) / chunk
    }

    private func endLease() {
        if leased { controllerBox.withLock { $0 }?.endLease() }
        leased = false
    }

    /// The most chunks that wait unread in a chunk stream.
    static let chunkBuffer = 32

    /// The chunks of the current take as they complete (from `append` or the microphone), each with the selected
    /// heads; the stream ends when the take finishes. Call after `startTake`. Since 2.0.2 a chunk can come again with
    /// the same `index` and `replaces == true` (the CPU engine's, after it confirmed that the Neural Engine missed
    /// speech there): replace that index and drop what you kept from it on; the later indexes follow in order.
    func chunks() -> AsyncStream<RawChunk> {
        // bounded: a reader that falls behind loses the oldest unread chunks, never the take (`finish` returns it whole)
        let (s, c) = AsyncStream<RawChunk>.makeStream(bufferingPolicy: .bufferingNewest(Self.chunkBuffer))
        stream?.finish()
        stream = c
        return s
    }

    /// Mono Float samples in -1...1 at 8 to 48 kHz. Returns each completed chunk's selected heads.
    @discardableResult
    func append(_ samples: [Float], sampleRate: Double = 16_000) throws(RecognizerError) -> [RawChunk] {
        guard takeOpen else { throw .sessionClosed }
        if converter == nil || converter?.inputRate != sampleRate {
            converter = try SampleRateConverter(inputRate: sampleRate)
        }
        // one input rate per take: the recorder ends the shared recording where the rate changes
        if let shareTake { try Contributions.recorder.audio(shareTake, samples, rate: sampleRate) }
        takeAudioSeconds += Double(samples.count) / sampleRate
        if !samples.isEmpty && !takeSamples.values.contains(where: { $0 > 0 }) {
            QuranLab.cloud?.analytics.markSessionOpen(cohort)
        }
        takeSamples[Int(sampleRate), default: 0] += samples.count
        takeAudioMs = takeSamples.reduce(0) { $0 + 1000 * $1.value / max(1, $1.key) }
        return try push(converter!.process(samples))
    }

    /// A PCM buffer (Float32 or Int16, any channel count, averaged to mono).
    @discardableResult
    func append(_ buffer: AVAudioPCMBuffer) throws(RecognizerError) -> [RawChunk] {
        let (s, rate) = try AudioFormat.samples(from: buffer)
        return try append(s, sampleRate: rate)
    }

    /// 16 kHz samples through the take's backend; a failover inside is handled here and invisible to the caller.
    private func push(_ s: [Float]) throws(RecognizerError) -> [RawChunk] {
        guard let runner else { throw .sessionClosed }
        liveCheck(runner)
        let out = try runner.push(s, takenAtMs: takeLive.fast ? nil : takeLive.takenAtMs)
        let chunks = apply(out)
        noteFailover()
        noteLive()
        // the recited detector is fed after each chunk, off the audio thread (17.5)
        if !chunks.isEmpty { recitedFeed() }
        return chunks
    }

    /// Applies what the runner added to the take: a truncation (a failover replaced chunks from there on), then the new
    /// chunks, handing out only those not handed out yet.
    private func apply(_ o: TakeRunner.Output) -> [RawChunk] {
        if let t = o.truncateTo, t < takeChunkFrames.count {
            take.truncate(n40: takeChunkFrames.prefix(t).reduce(0, +))
            takeChunkFrames.removeLast(takeChunkFrames.count - t)
            if t < takeChunkSpeech.count { takeChunkSpeech.removeLast(takeChunkSpeech.count - t) }
        }
        // a confirmed blank disagreement: the CPU's chunks are handed out again from the first one in question
        if let r = o.redeliverFrom { delivered = min(delivered, max(0, r)) }
        // a live swap: nothing is replaced, the accelerator's chunks follow the CPU's (30.5)
        if let f = o.liveSwapFrom { liveSwapNoted = f }
        return deliver(o.chunks)
    }

    // MARK: live promotion

    /// 30.2 and 30.11, before each piece of a take: the take's decide is made at its first piece for a take on the CPU
    /// engine (with the word bar, the Session's source, the config's flag and whether the app asked for the CPU engine),
    /// and told what changed since the last piece: the pipeline's conditions and what the Session knows, and whether the
    /// build of the take's key is ready (promoted, loaded and warm). The decide starts an attempt when its rule holds;
    /// the runner then leases the build for the replay (the lease is held from there, so that nothing else runs on the
    /// build meanwhile: no other session, no warm-up that would reset its stream).
    private func liveCheck(_ runner: TakeRunner) {
        guard forced == nil, !ModelContexts.isCPUOnly(context) else { return }
        if !liveBegun {
            liveBegun = true
            guard !runner.onAccelerator, runner.chunks == 0 else { return }
            var i = LiveTake.Init(context: context)
            i.wordBar = model.vocabulary.symbols.firstIndex(of: "|")
            i.fast = takeLive.fast
            i.flagOn = liveFlagOn()
            // 30.2 item 2: the app asked for the CPU engine (its accelerator is never loaded for it: nothing counted)
            i.appCPU = requested == .exact
            if let d = liveDevice() {
                i.device = d
                liveFedDevice = d
            }
            runner.liveBegin(i)
            let box = controllerBox
            runner.liveLease = { box.withLock { $0 }?.leaseForSession() }
            var p = TakeRunner.LivePolicy()
            p.tolerance = acceleratorModel.withLock { $0 }.manifest.rawTolerance(build: buildKey)
            runner.livePolicy = p
        }
        guard let t = runner.liveTake, t.state != .ended, t.state != .accel, t.state != .failedOver else { return }
        let c = controllerBox.withLock { $0 }
        if let c { refreshLiveConditions(c) }
        if let d = liveDevice(), d != liveFedDevice {
            liveFedDevice = d
            runner.liveConditions(LiveRules.DeviceChange(d))
        }
        // ready: only for an app that let the SDK choose, and once the conditions were read (the first reading is
        // under way: a later piece tells it)
        let ready = requested == .automatic && c?.state == .ready && liveConditions != nil
        if ready != liveFedReady {
            liveFedReady = ready
            if ready { runner.liveReady() } else { runner.liveUnready("the build stopped being ready") }
        }
        noteLive()
    }

    /// What the Session knows for the start rule, before a piece.
    func noteLiveInputs(_ l: LiveInputs) { takeLive = l }

    /// 30.1: an interruption of the take (a call, another app's audio) began or ended: a stall while it lasts.
    func liveInterrupted() { runner?.liveInterrupted() }
    func liveResumed() { runner?.liveResumed() }

    /// The first accelerator chunk of a live swap since the last call, once.
    func takeLiveSwapNoted() -> Int? {
        defer { liveSwapNoted = nil }
        return liveSwapNoted
    }

    /// 30.8: `flags.live_promotion` of the signed config in force (or the tests' own).
    private func liveFlagOn() -> Bool {
        let flag: JSONValue?
        if let f = Self.liveFlagOverride.withLock({ $0 }) { flag = f() } else { flag = QuranLab.cloud?.currentConfig?.flags.live_promotion }
        return LivePromotion.configOn(flag)
    }

    /// The pipeline's conditions as last read, with what the Session knows; nil before the first reading.
    private func liveDevice() -> LiveRules.Device? {
        guard let now = liveConditions?.value else { return nil }
        return LivePromotion.device(now, finishing: takeLive.finishing,
                                    sourceLeftSeconds: takeLive.sourceSeconds.map { max(0, $0 - takeAudioSeconds) })
    }

    /// The pipeline's conditions (battery, Low Power Mode, thermal state) are read off the audio path: the battery is
    /// read on the main actor on iOS. A piece uses the last reading; one older than `liveConditionsEvery` is renewed.
    private func refreshLiveConditions(_ c: AcceleratorController) {
        if let l = liveConditions, Date().timeIntervalSince(l.at) < Self.liveConditionsEvery { return }
        guard !liveConditionsFetching else { return }
        liveConditionsFetching = true
        let probe = c.env.conditions
        Task.detached(priority: .utility) { [weak self] in
            let v = await probe()
            await self?.setLiveConditions(v)
        }
    }

    private func setLiveConditions(_ v: PromotionConditions) {
        liveConditions = (Date(), v)
        liveConditionsFetching = false
    }

    /// After the runner's call: the lease an attempt took is the take's; an attempt that ended; the take's tally. A
    /// swap makes the take an accelerator take (its recited journal closed first, then the CPU engine let go); any
    /// other outcome leaves it on the CPU engine, writes the record by the failover's rule for the same trouble, and
    /// gives the build back. The tally (once, at the take's end) goes to the promotions entry of the key (30.9).
    private func noteLive() {
        guard let runner else { return }
        if runner.takeLiveLeased() { leased = true }
        if let e = runner.takeLiveEnd() {
            if e.outcome == .swapped {
                activeBackend = .neuralEngine
                closeRecitedAtSwap(runner.retiredCPU)
                runner.releaseRetiredCPU()
                Self.debugLog("live promotion: swapped to the accelerator at chunk \(e.fromChunk ?? -1)")
            } else {
                Self.debugLog("live promotion: \(e.outcome.rawValue): \(e.detail)")
                controllerBox.withLock { $0 }?.liveEnded(e, session: takeID)
                endLease()
            }
        }
        if let t = runner.takeLiveTally(), !t.isEmpty { controllerBox.withLock { $0 }?.liveTally(t) }
    }

    /// 30.5: what the CPU engine kept for the take (the Core's recited journal, on its stream) closes at the swap, as at
    /// the end of a take, with the chunks it saw. Whether it counts is decided when the take ends (`recitedEnd`).
    /// SDK 4.1.0: no search at the swap: the journal keeps the units the CPU engine saw, and the take's end decides
    /// whether the search runs (`RecitedDecision`). To 4.0.5 the search ran here.
    private func closeRecitedAtSwap(_ engine: (any CPUStreamEngine)?) {
        guard let id = recitedTake, let host = recitedHost else { return }
        recitedTake = nil
        recitedHost = nil
        let e = engine as? CoreStreamEngine
        if let e { _ = e.withStream { e.model.host.recitedFeed($0) } }
        feedGate.close(id)
        swapRecited = (id, host)
    }

    /// After a failover in this take: the CPU engine from here on, the build's fate by the cause (a single deadline miss
    /// keeps it promoted), the counters, the incident report. The app gets no error.
    private func noteFailover() {
        guard let runner, let f = runner.failover, lastFailover == nil else { return }
        lastFailover = f
        activeBackend = .exact
        fallbackReason = f.cause == .nonFinite ? .nonFinite : f.cause == .deadline ? .deadline : .other
        fallbackDetail = f.detail
        if let c = controllerBox.withLock({ $0 }), leased {
            c.failedOver(f, session: takeID)
        } else if forced != nil {
            forced = nil
            fixedState = .disabled("failover: \(f.detail)")
            QuranLab.record(.fallback(fallbackReason!, cohort: cohort))
        }
    }

    /// Chunks past the ones already handed out: kept in the take, the selected heads handed out.
    private func deliver(_ chunks: [HeadsBuffer]) -> [RawChunk] {
        var out: [RawChunk] = []
        let keep = selection.heads.union(HeadID.kept)
        let ms = runner?.chunkMs ?? 320
        let blank = model.vocabulary.blank
        for c in chunks {
            take.append(c.keeping(keep))
            let index = takeChunkFrames.count
            takeChunkFrames.append(c.n40)
            let speech = SpeechTracker.speechFrames(SpeechTracker.active(logProbs: c.top1(.logProbs), timing: c.top1(.timingLogProbs), blank: blank))
            takeChunkSpeech.append((DayMath.localHour(Date()), speech))
            if index >= delivered {
                // speech and silence are read from the engine's own chunk: the timing head is there whatever the
                // app selected
                let active = SpeechTracker.active(logProbs: c.top1(.logProbs), timing: c.top1(.timingLogProbs), blank: blank)
                let chunk = RawChunk(index: index, startMs: index * ms, heads: c.keeping(selection.heads), replaces: index < handedOut,
                                     active: active)
                out.append(chunk)
                stream?.yield(chunk)
                delivered = index + 1
                handedOut = max(handedOut, delivered)
            }
        }
        if coldStart == nil, !out.isEmpty { coldStart = Date().timeIntervalSince(created) * 1000 }
        return out
    }

    private var coldStart: Double?

    /// The end of the take (the resampler's tail, the 1.05 s flush): every head of the take. The chunks the flush
    /// completes are in `lastChunks`.
    @discardableResult
    func finish() async throws(RecognizerError) -> HeadsBuffer {
        guard takeOpen else { throw .sessionClosed }
        var out: [RawChunk] = []
        // the resampler's tail is no piece of the source: never late (30.1)
        takeLive.takenAtMs = nil
        do throws(RecognizerError) {
            if let tail = converter?.flush(), !tail.isEmpty { out += try push(tail) }
            guard let runner else { throw RecognizerError.sessionClosed }
            out += apply(try runner.finish())
            noteFailover()
            noteLive()
        } catch {
            endTake(completed: false)
            throw error
        }
        lastChunks = out.map(\.heads)
        lastFlush = out
        endTake(completed: true)
        return take
    }

    /// The end of a take at one of its chunks, without the flush (a take that ended on silence, SDK 3.0.0): the take's
    /// heads up to and including that chunk. What the engine ran after it is not part of the take.
    func finish(atChunk index: Int) -> HeadsBuffer {
        guard takeOpen else { return take }
        if index + 1 < takeChunkFrames.count {
            take.truncate(n40: takeChunkFrames.prefix(index + 1).reduce(0, +))
            takeChunkFrames.removeLast(takeChunkFrames.count - index - 1)
            if index + 1 < takeChunkSpeech.count { takeChunkSpeech.removeLast(takeChunkSpeech.count - index - 1) }
        }
        lastChunks = []
        lastFlush = []
        // a live swap after that chunk served nothing of the take: it is the CPU engine's (30.9)
        if let from = runner?.liveSwapFrom, from > index { activeBackend = .exact }
        takeEndChunk = index + 1
        endTake(completed: true)
        return take
    }

    /// The chunks `finish` ran (the flush's).
    private(set) var lastChunks: [HeadsBuffer] = []
    /// The same chunks with their indexes (what a Session hands out as the take's last chunks).
    private(set) var lastFlush: [RawChunk] = []

    private func endTake(completed: Bool) {
        guard takeOpen else { return }
        takeOpen = false
        recitedEnd(completed: completed)
        // SDK 3.1.1: a take that ends, cancelled or finished, before one sample of audio was pushed or captured is not
        // a session: it records nothing in the telemetry (no session, no aborted take, no duration, no backend). What
        // else it did stays: the recognizer for its options was made and warmed, which is why an app opens one.
        let hadAudio = takeSamples.values.contains { $0 > 0 }
        lastTakeHadAudio = hadAudio
        if let runner {
            // SDK 4.0.2: the take's hold on its model ends (finished, cancelled or failed): an install goes ahead
            runner.letGoModel()
            // a cancelled take's verification stops; a session on the build adds its warm chunk times and counts the
            // blank suspicions the CPU engine confirmed as correct
            runner.dropVerification()
            // 30.7: the take's end in its decide (a no-op after `finish`): an attempt still running ends (aborted), and
            // the take's tally goes to the day's `live` object (30.9)
            runner.liveEndTake(samples: takeEndChunk.map { $0 * runner.chunkSamples }, why: completed ? "finish" : "cancel")
            noteLive()
            if leased, let c = controllerBox.withLock({ $0 }) {
                c.sessionEnded(warmMs: runner.takeWarmMs, blankConfirmedOK: runner.blankConfirmedOK)
            }
        }
        takeEndChunk = nil
        endLease()
        stream?.finish()
        stream = nil
        // the shared recording stays open for the next take in a row (the join window), or closes
        if let shareTake { Contributions.recorder.takeEnded(shareTake, completed: completed) }
        shareTake = nil
        activity?.end()
        activity = nil
        if hadAudio { QuranLab.cloud?.analytics.markSessionClosed() }
        let waiting = idleWaiters
        idleWaiters = []
        for w in waiting { w.resume() }
        // the promotion: a first run starts after the first finished session; later, a waiting run resumes
        if completed, let c = controllerBox.withLock({ $0 }), c.state != .ready, !c.isRunning,
           !(promoteOnly && c.record?.status == .ready) {
            startPipeline(priority: .background)
        }
        let first = Self.firstSessionOfLaunch.withLock { v -> Bool in defer { v = false }; return v }
        guard hadAudio else { return }
        var t = SessionTelemetry(cohort: cohort, audioSeconds: takeAudioSeconds, chunkSeconds: runner?.chunkSeconds ?? [],
                                 chunkAudioSeconds: Double(runner?.chunkMs ?? 320) / 1000, coldStartMs: first ? coldStart : nil)
        t.counts = completed
        if completed {
            // what the model itself gave for this take: its audio, speech and silence frames (from log_probs and
            // the timing head, which the take keeps whatever was selected), the tokens of each selected CTC head, the
            // compute time, and the decoded tokens' margins and confidences
            let heads = take
            t.count(audioMs: takeAudioMs, selected: HeadID.ctc.filter { selection.contains($0) }.map(\.rawValue),
                    computeMicroseconds: (runner?.chunkSeconds ?? []).reduce(0) { $0 + Int(($1 * 1_000_000).rounded()) },
                    ids: { HeadID(rawValue: $0).map { heads.top1($0) } ?? [] })
            for c in takeChunkSpeech where c.frames > 0 { t.hourSpeechMs[c.hour, default: 0] += c.frames * SpeechTracker.frameMs }
            let d = decoded()
            t.margins = d.tokens.map(\.margin)
            t.confidences = d.tokens.compactMap(\.confidence)
        }
        QuranLab.record(.sessionFinished(t))
    }
    // MARK: the recited range (SDK 3.2 in the Core: contract 17.1, 17.5, 17.6)

    /// The take's id in the Core's recited journal while it runs, and that Core.
    private var recitedTake: UInt64?
    private var recitedHost: CoreHost?
    /// The journal's take the Neural Engine's queued feeds belong to.
    private nonisolated let feedGate = RecitedFeedGate()
    /// The take that ended last with its Heads: its id and its decision (SDK 4.1.0: the search waits for the app's
    /// report, `RecitedDecision`).
    private var lastRecited: (take: UInt64?, decision: RecitedDecision?) = (nil, nil)

    /// The take that ended last in the journal and its decision; the Session counts it (`TajweedSession.ended`).
    func recitedOutcome() -> (take: UInt64?, decision: RecitedDecision?) { lastRecited }

    /// SDK 4.1.0: the Neural Engine's stream that runs the take now, when it is the Core's (`CoreAcceleratorStream`), with
    /// its executor; nil while the CPU engine runs it (from the start, or after a failover).
    private var acceleratorTake: (exec: AcceleratorExecutor, stream: CoreAcceleratorStream)? {
        guard let exec = runner?.accelerator, let s = exec.backend as? CoreAcceleratorStream else { return nil }
        return (exec, s)
    }

    /// A take opens in the Core's journal when the detector runs here: analytics on, `flags.recited` not false, and
    /// the build's prebuilt index loaded in the Core (a build without one leaves the app's reports to count).
    /// SDK 4.1.0: also a take the Neural Engine runs, on its model's Core (the CPU engine is closed for it). To 4.0.5 only
    /// a take that started on the CPU engine opened one, so a take on a promoted build was never searched or measured.
    private func recitedBegin() {
        lastRecited = (nil, nil)
        recitedTake = nil
        recitedHost = nil
        swapRecited = nil
        guard RecitedSwitch.detectorOn else { return }
        let host: CoreHost
        if let e = exact {
            host = e.model.host
        } else if let a = acceleratorTake, let m = a.stream.coreModel {
            host = m.host
        } else {
            return
        }
        guard ProtectedRuntime.current.withLock({ $0 })?.recitedReady(host) == true else { return }
        let id = UInt64.random(in: 1...UInt64.max)
        let analytics = QuranLab.cloud?.analytics
        guard RecitedDecision.open(take: id, pending: { analytics?.recitedBegan(id) }, begin: { host.recitedBegin(id) },
                                   dropped: { analytics?.recitedDropped(id) }) else { return }
        recitedTake = id
        recitedHost = host
        feedGate.open(id)
    }

    /// The take's units so far: the stream's greedy transcript (the Core journals it; a kill loses at most the units
    /// since its last write). SDK 4.1.0: on the Neural Engine, its own stream's, fed on its queue after the chunk it ran
    /// (never on the audio thread, never beside a call of the stream); after a failover, the CPU stream's from there on.
    /// After a failover whose CPU engine replayed only the take's last chunks, nothing more is fed: the journal keeps the
    /// units the Neural Engine fed before the failover, and the take is decided from those, never replaced by a part of
    /// the take (`qlc_recited_feed_stream` replaces the take's units). The trade-off: what the take recited after such a
    /// failover is not in its search, so a take that failed over this way counts the ayahs it recited before it. (Joining
    /// the two needs the units of each chunk, fed as a list; the CPU stream gives the take's transcript as a whole.)
    private func recitedFeed() {
        guard let id = recitedTake, let host = recitedHost else { return }
        if let a = acceleratorTake {
            let gate = feedGate
            a.exec.enqueue { (backend: any AcceleratorBackend) in gate.feed(id) { Self.feed(backend, host) } }
            return
        }
        guard let e = exact, Self.cpuFeeds(wholeTake: runner?.cpuHasWholeTake) else { return }
        _ = e.withStream { e.model.host.recitedFeed($0) }
    }

    /// Whether the CPU engine's stream feeds the journal: only when it holds the whole take (a take on
    /// it from its start, or a failover that replayed the whole take).
    nonisolated static func cpuFeeds(wholeTake: Bool?) -> Bool { wholeTake ?? true }

    /// The Neural Engine's stream's units into the Core's journal (`qlc_recited_feed_stream`), on the accelerator's queue.
    private static func feed(_ backend: any AcceleratorBackend, _ host: CoreHost) {
        guard let s = backend as? CoreAcceleratorStream else { return }
        let st = s.stream.withStream { host.recitedFeed($0) } ?? Int32(QLC_E_ARG)
        #if DEBUG
        StagingHooks.acceleratorFeeds.withLock { $0.append(st) }
        #endif
        if st < 0 { debugLog("recited: the Core took no units from the Neural Engine's stream (\(st))") }
    }

    /// The end of the take in the journal: its last units fed, and its decision kept for the Session when it ended
    /// with its Heads (SDK 4.1.0: the search waits for the app's report, `RecitedDecision`); a cancelled or failed take
    /// is closed without a search (a blank take in its place, so it never comes back as an open take) and counts
    /// nothing. To 4.0.5 every take's end ran the search, a cancelled one's too.
    private func recitedEnd(completed: Bool) {
        let ended: (take: UInt64, host: CoreHost)?
        if let s = swapRecited {
            // closed at a live swap already (30.5): only the decision is left
            swapRecited = nil
            ended = s
        } else if let id = recitedTake, let host = recitedHost {
            recitedTake = nil
            if let a = acceleratorTake {
                // the Neural Engine's last units, on its queue after the take's last call (bounded: a hung stream feeds
                // nothing more, and the journal keeps what it had). A feed still queued when the
                // bound passes is dropped when it runs (the take closed here), never fed into the next take
                let gate = feedGate
                a.exec.perform(timeout: 2) { (backend: any AcceleratorBackend) in gate.feed(id) { Self.feed(backend, host) } }
            } else if let e = exact, Self.cpuFeeds(wholeTake: runner?.cpuHasWholeTake) {
                _ = e.withStream { e.model.host.recitedFeed($0) }
            }
            feedGate.close(id)
            ended = (id, host)
        } else {
            ended = nil
        }
        recitedHost = nil
        guard let ended else { return }
        let decision = RecitedDecision(take: ended.take, host: ended.host)
        if completed {
            lastRecited = (ended.take, decision)
        } else {
            decision.drop()
        }
    }

    /// Ends the take without results (the learner left); a shared session is kept only as far as it got.
    func cancelTake() async {
        endTake(completed: false)
    }

    // MARK: layers

    /// Whether the CPU stream holds exactly this take's heads (it ran it all, or replayed all of it).
    private var cpuHoldsTake: Bool { activeBackend == .exact && (runner?.cpuHasWholeTake ?? false) }

    /// The heads of the take so far (the selected ones, with `log_probs` and `conf` for the decoded layer).
    func heads() -> HeadsBuffer { take }

    /// The decoded layer of the take so far: per frame top-1 and runner-up, the greedy tokens with confidence and
    /// margin, words and times.
    func decoded() -> DecodedTake {
        // the top-2 of every frame from the take's log_probs (the Core's top-K, `qlc_topk`): the Core
        // hands out outputs, not its stream's own tables
        let frames: [DecodedTake.Frame]? = nil
        var d = DecodedTake(heads: take, vocabulary: model.vocabulary, frames: frames)
        d.ranked = try? ranking(.logProbs, k: 2)
        return d
    }

    /// The decoded layer with log_probs ranked `topK` deep per frame (1 to 38; 38 is the whole ranked list).
    func decoded(topK: Int) throws(RecognizerError) -> DecodedTake {
        var d = decoded()
        d.ranked = try ranking(.logProbs, k: topK)
        return d
    }

    /// Any head with a distribution ranked `k` deep per frame, over the take so far: the token heads (k 1 to 38) and
    /// the class heads (gem, attr_tafkheem, attr_ghunna, attr_qalqalah, attr_face; k up to their class count), with
    /// the token or class names. From the engine: the CPU stream's own ranking (`zf_tajweed_stream_topk`) on the CPU
    /// engine, `zf_tajweed_topk` on heads from the Neural Engine. The head must be in the take (`log_probs`
    /// always is; select others with `HeadSelection`).
    func ranking(_ head: HeadID, k: Int) throws(RecognizerError) -> TajweedRanking {
        let names = head.classNames(vocabulary: model.vocabulary)
        let frames = head.frameMs == 40 ? take.n40 : take.n20
        _ = frames
        return try TajweedRanking.rank(take[head], head: head, k: k, names: names)
    }
}

/// The journal's take that the Neural Engine's queued feeds belong to. `qlc_recited_feed_stream`
/// names no take, so a feed checks, on the accelerator's queue right before it runs, that its take is still the one open
/// in the journal, and holds the gate while it feeds (a close waits for a feed under way). A feed of a take that ended
/// (its end's feed timed out and ran late) or of a take before is dropped, never fed into whatever take is open.
final class RecitedFeedGate: @unchecked Sendable {
    private let lock = NSLock()
    private var live: UInt64?

    /// The take `id` opened in the journal.
    func open(_ id: UInt64) {
        lock.lock()
        live = id
        lock.unlock()
    }

    /// The take `id` closed: its feeds still queued are dropped.
    func close(_ id: UInt64) {
        lock.lock()
        if live == id { live = nil }
        lock.unlock()
    }

    /// Runs `body` (a feed of take `id`) only while `id` is the open take; false when it was dropped.
    @discardableResult
    func feed(_ id: UInt64, _ body: () -> Void) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard live == id else { return false }
        body()
        return true
    }
}
