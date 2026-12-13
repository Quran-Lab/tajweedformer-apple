import Foundation

/// One verified model build on this device: its version, contexts, tokens, calibration and reference data and
/// sample clips. It holds the engine and, once promoted, the Neural Engine's build. Made by
/// `client.model()` (download, verify, open, warm) and by nothing else: a model comes from Quran Lab's server
/// through the Client, and no call opens a folder the app supplies (`TajweedModel.open(_:)` did, to 3.0.1).
///
/// A Model has one open Session at a time; a take is `listen()` or `session()`, and the next take is a new Session.
public final class TajweedModel: Sendable {
    private struct State {
        var folder: ModelFolder
        var recognizer: TajweedRecognizer?
        var recognizerKey = ""
        /// The context of `recognizer`, the engine the Model runs.
        var recognizerContext: String?
        var reference: ModelReference?
        var open: UUID?
        var closed = false
        var bounds = TakeBounds.standard
        /// SDK 4.0.5 (developer report, item 3): the Neural Engine's controller of the engine an options change replaced,
        /// kept with its loaded and warm build: the new engine of the same build gets the same controller
        /// (`AcceleratorController.shared`) and runs on it at once. To 4.0.4 the warm build went with the old engine, and
        /// a take with other options waited for it to load again.
        var warm: AcceleratorController?
    }

    private let state: Locked<State>
    /// The Client that made it (kept alive with it); nil for a folder the SDK's own tests opened.
    let client: TajweedClient?

    /// Internal: an app cannot make a Model from a folder. `client.model()` makes it from the Client's own download;
    /// the SDK's tests make one from a verified test folder.
    init(_ folder: ModelFolder, client: TajweedClient?) {
        state = Locked(State(folder: folder))
        self.client = client
        ModelsInUse.add(self, folder.directory)
    }

    deinit { ModelsInUse.remove(self) }

    var folder: ModelFolder { state.withLock { $0.folder } }

    /// The bounds of the takes this Model starts from here on (`TakeBounds.standard`; tests set small ones).
    func setBounds(_ bounds: TakeBounds) { state.withLock { $0.bounds = bounds } }

    // MARK: what the model is

    /// The model's id, `"v4.0"`.
    public var id: String { folder.manifest.modelID }
    /// The model's version, `"4.0.0"`.
    public var version: String { folder.version }
    /// The build id of this folder, for diagnostics only (a new CoreML build of the same weights is a new build of
    /// the same version).
    public var build: String { folder.build }
    /// The contexts the model can run (response time: `c8_l64` 160 ms, `c16_l64` 320 ms, `c24_*` 480 ms), the model's
    /// own default first.
    public var contexts: [String] { folder.contexts }
    /// The context a Session runs when its options name none: Quran Lab's config for this app, else the model's own.
    public var defaultContext: String { Self.defaultContext(folder) }

    /// The length of a chunk of `context`, in milliseconds.
    public func chunkMs(_ context: String) throws(TajweedError) -> Int {
        guard contexts.contains(context) else { throw .argument("context \(context) is not one of \(contexts.joined(separator: ", "))") }
        return TajweedRecognizer.chunkMs(context: context)
    }

    /// The vocabulary: token names and ids, the blank and the word bar.
    public var tokens: TajweedTokens { TajweedTokens(vocabulary: folder.vocabulary) }

    /// calibration.json as shipped: read-only data for an app's own judge. The SDK never applies it. Nil when the
    /// folder has none.
    public var calibration: TajweedCalibration? { TajweedCalibration(folder) }

    /// The reference data of each ayah, read-only data for an app's own judge: its units, and (SDK 4.1.0) its words with
    /// their flags, madd entries and forms (`words`, `crossAyah`, `names`). Not part of the model's download:
    /// `reference.fetch()` brings it, once. Nil when there is none for this model: SDK 4.1.0, there is
    /// when the config names a reference pack for the model's tokens, a stored pack has them, or the build ships its own
    /// table (encrypted, read by the Core at the first `units` call after the model opened, with the lease).
    public var reference: TajweedReference? {
        // a Model of a Client downloads the table through it; a folder a test opened has only what is in the folder
        var download: (@Sendable (ModelFolder, ModelManifest.File) async throws -> Void)?
        if client != nil { download = Self.fetchReference }
        let source = download
        let packs = Self.packSource()
        let table: ModelReference? = state.withLock { (s: inout State) -> ModelReference? in
            if let r = s.reference { return r }
            let file = s.folder.referenceFile, tokens = s.folder.manifest.tokensSHA256
            guard file != nil || packs.named(for: tokens) != nil || packs.store.stored(tokens: tokens) != nil else { return nil }
            // SDK 4.0.2: the model opens again for the table with its engine's context, else the default one
            let folder = s.folder
            let context: @Sendable () -> String = { [weak self] in
                let engine: String? = self?.state.withLock { $0.recognizer == nil ? nil : $0.recognizerContext } ?? nil
                return engine ?? Self.defaultContext(folder)
            }
            let r = ModelReference(folder: s.folder, file: file, download: source, context: context, packs: packs)
            s.reference = r
            return r
        }
        guard let table else { return nil }
        return TajweedReference(table: table)
    }

    /// SDK 4.1.0: the reference pack's sources: the pack the Client's config in force names, the packs
    /// stored beside the models, and its bytes through the Client's `models` hosts.
    static func packSource() -> PackSource {
        let storage = QuranLab.cloud?.storage ?? QuranLab.configuration.storageDirectory
        var get: (@Sendable (ReferencePack) async throws -> Data)?
        if QuranLab.cloud != nil {
            get = { (p: ReferencePack) async throws -> Data in
                guard let cloud = QuranLab.cloud else { throw CloudError.offline("the Client was closed") }
                return try await cloud.referencePackBytes(p)
            }
        }
        return PackSource(named: { () -> (configured: Bool, pack: ReferencePack?) in
                              guard let c = QuranLab.cloud?.currentConfig else { return (false, nil) }
                              return (true, c.referencePack)
                          },
                          store: ReferencePacks(storage: storage), get: get,
                          deviceTokens: { () -> Set<String>? in
                              guard let cloud = QuranLab.cloud else { return [] }
                              return cloud.store.tokensOnDevice()
                          })
    }

    /// Downloads one file of a model on the device through the Client's server client.
    private static func fetchReference(_ folder: ModelFolder, _ file: ModelManifest.File) async throws {
        guard let cloud = QuranLab.cloud else { throw RecognizerError.offline("the Client was closed") }
        // SDK 4.1.0: a take on the model waits 10 s at most for this call (`session_open` past it)
        try await cloud.updater.install(file, of: folder, takeWait: ModelUpdater.appTakeWait)
    }

    /// Short recitations to run without a microphone (`listen(from:)`): the folder's self-test clips, else the
    /// three clips the SDK carries.
    public var sampleClips: [TajweedClip] {
        let f = folder
        if f.verifiedFiles.contains("selftest/selftest.json"), let set = SelfTestSet.load(f.directory, context: f.manifest.defaultContext) {
            return set.clips.map { TajweedClip(name: $0.id, kind: $0.planted ? "planted" : "clean", samples: $0.samples) }
        }
        return ((try? SelfTestClips.load())?.clips ?? []).map { TajweedClip(name: $0.name, kind: "clean", samples: $0.samples) }
    }

    /// The Backend the next take of the engine the Model holds now runs on: the engine of its last Session or
    /// `prepare(options:)` (`cpu` before either). A Session with other options gets its own engine, which may start
    /// elsewhere: await `prepare(options:)` with a take's options before the take to have its engine loaded and warm.
    /// The stage says where the Neural Engine's build stands: `downloading`, `compiling` and `testing` while it is
    /// promoted, `loading` while a build promoted earlier is loaded again, `promoted` once takes run on it, `demoted`
    /// with a reason (`not_attested`: this install is not attested by App Attest, so it runs on the CPU engine). An
    /// engine of `backend: .cpu` reads `cpu`: its takes always run on the CPU engine.
    public var backend: TajweedBackend {
        get async {
            guard let r = state.withLock({ $0.recognizer }) else { return .cpu }
            return await r.backendNext
        }
    }

    /// The Backend a Session with the default options would use now (the default context, `backend: .auto`): what
    /// `diagnose()` reports. A promoted build reads `promoted` from the stored promotion state, whatever Session
    /// the Model ran last. While the Model's engine is the default Session's, a promotion that is still running
    /// shows the stage it is at.
    func defaultBackend() async -> TajweedBackend {
        let f = folder
        let context = Self.defaultContext(f)
        let stored = TajweedClient.storedBackend(f, context: context)
        if stored.stage == .promoted { return stored }
        let mine = "\(f.directory.path)|\(context)|\(TajweedSessionOptions.Backend.auto.rawValue)|"
        let engine = state.withLock { (s: inout State) -> TajweedRecognizer? in s.recognizerKey.hasPrefix(mine) ? s.recognizer : nil }
        if let engine { return await engine.backendNext }
        return stored
    }

    // MARK: takes

    /// A Session fed by the SDK's microphone: asks for the permission, captures at the device's rate and carries
    /// that rate to the Session. Interruptions, route changes and the app leaving the foreground are handled and
    /// reported on `session.events`. Throws `microphone_denied` when the permission is refused. Nothing is captured
    /// before this call or after the take ends.
    public func listen(options: TajweedSessionOptions = TajweedSessionOptions()) async throws(TajweedError) -> TajweedSession {
        try await listen(options: options, device: Microphone())
    }

    /// The same path with no microphone: a Session fed by one of `sampleClips`, at real-time pace or (with
    /// `options.pace = .fast`) as fast as the engine takes it. The take ends with `ended(.sourceEnd)`.
    public func listen(from clip: TajweedClip, options: TajweedSessionOptions = TajweedSessionOptions()) async throws(TajweedError) -> TajweedSession {
        try await listen(from: clip.samples, sampleRate: TajweedClip.sampleRate, options: options)
    }

    /// The same with samples the app already has: mono, -1...1, at `sampleRate`.
    public func listen(from samples: [Float], sampleRate: Double,
                       options: TajweedSessionOptions = TajweedSessionOptions()) async throws(TajweedError) -> TajweedSession {
        try Self.check(sampleRate: sampleRate)
        let session = try await start(options, pushed: false)
        session.noteSource(seconds: Double(samples.count) / sampleRate)
        let source = ClipSource()
        session.attach(source)
        source.start(samples: samples, rate: sampleRate, pace: options.pace, session: session)
        return session
    }

    /// A Session the app pushes audio into (`session.push(_:)`), at `options.sampleRate`.
    public func session(options: TajweedSessionOptions = TajweedSessionOptions()) async throws(TajweedError) -> TajweedSession {
        try Self.check(sampleRate: options.sampleRate)
        return try await start(options, pushed: true)
    }

    /// Warms the engine for the Session these options describe, ahead of its first take. `client.model()` warms the
    /// default Session only; a Session with another context, other heads or another backend gets its own engine,
    /// which is otherwise made when its first take opens, too late for that take to start on the Neural Engine.
    /// Call this once with the options your takes use (their `context`, `heads` and `backend`; the other fields are
    /// not read): the context's files are fetched when they are not on the device yet, the CPU engine is built, and
    /// the call waits until the Neural Engine's build for these options is ready or will not be. It returns the
    /// Backend the next Session with the same options starts on: the accelerator where this device has one for
    /// them, else the CPU engine, with the stage and reason `backend` reports. Where no accelerator applies (an
    /// older system, a CPU-only context, `backend: .cpu`) it returns at once with the CPU engine. A second call with
    /// the same options finds the engine warm and does nothing more. A Session with other options is not covered
    /// by it: it gets its own engine as before.
    /// On a device that has not promoted the build yet, the wait includes the promotion (the build's download, on
    /// whatever network the device has, its compilation and its test, up to ten minutes); takes can run meanwhile on the CPU
    /// engine. While a Session is open the call throws `session_open`: it is for the time before a take.
    @discardableResult
    public func prepare(options: TajweedSessionOptions = TajweedSessionOptions()) async throws(TajweedError) -> TajweedBackend {
        let selection = try Self.selection(options.heads)
        let context = options.context ?? Self.defaultContext(folder)
        guard folder.manifest.contexts.contains(context) else {
            throw .argument("context \(context) is not one of \(folder.manifest.contexts.joined(separator: ", "))")
        }
        enum Standing { case closed, busy, free }
        let standing = state.withLock { (s: inout State) -> Standing in
            if s.closed { return .closed }
            return s.open != nil ? .busy : .free
        }
        switch standing {
        case .closed: throw TajweedError(.modelMissing, ["detail": "this TajweedModel was closed"])
        case .busy: throw TajweedError(.sessionOpen)
        case .free: break
        }
        let fetched = try await files(for: context)
        do throws(RecognizerError) {
            let r = try engine(fetched, context: context, backend: options.backend, selection: selection)
            // warm already (an earlier prepare, or takes with these options): nothing more to do
            let now = await r.backendNext
            if now.kind == .accelerator { return now }
            // SDK 4.0.3: a wait for another Client's take on the Core's model suspends (ProtectedRuntime.asyncOpen)
            try await ProtectedRuntime.asyncOpen(fetched, context: context) { () async throws(RecognizerError) in try await r.prepare() }
            _ = await r.awaitReady(timeout: Self.prepareWait)
            return await r.backendNext
        } catch {
            throw TajweedError(from: error)
        }
    }

    /// The longest `prepare(options:)` waits for the Neural Engine's build (a first promotion downloads, compiles
    /// and tests it).
    static let prepareWait: TimeInterval = 600

    /// Releases the engine. An open Session is cancelled.
    public func close() async {
        let (r, reference) = state.withLock { (s: inout State) -> (TajweedRecognizer?, ModelReference?) in
            defer { s.recognizer = nil; s.closed = true; s.warm = nil }
            return (s.recognizer, s.reference)
        }
        await r?.cancelTake()
        // SDK 4.1.0: the reference pack's reader is kept with the model until it closes
        reference?.close()
        QuranLab.cloud?.analytics.closeSession()
        client?.forget(self)
        ModelsInUse.remove(self)
    }

    /// SDK 4.0.1: the Model `client.model()` made and does not hand out (its warm-up threw) is
    /// closed, never dropped open. Its engine goes, and with `closingCore` the Core's open model of its folder is
    /// closed too when nothing runs on it (no Model the Client holds uses that folder). It was never the app's, so no
    /// session analytics are ended for it.
    func discard(closingCore: Bool) async {
        let (r, f) = state.withLock { (s: inout State) -> (TajweedRecognizer?, ModelFolder) in
            defer { s.recognizer = nil; s.closed = true }
            return (s.recognizer, s.folder)
        }
        await r?.cancelTake()
        if closingCore { ProtectedRuntime.current.withLock { $0 }?.closeIdleModel(of: f) }
        ModelsInUse.remove(self)
    }

    // MARK: internals

    /// `listen()` with the device given (the SDK's microphone; a fake in tests).
    func listen(options: TajweedSessionOptions, device: any CaptureDevice) async throws(TajweedError) -> TajweedSession {
        guard await device.authorize() else { throw TajweedError(.microphoneDenied) }
        let session = try await start(options, pushed: false)
        do throws(RecognizerError) {
            try device.open(deliver: { samples, rate in session.feed(samples, rate: rate) },
                            notice: { n in session.notice(n) })
        } catch {
            await session.cancel()
            throw TajweedError(from: error, stage: "audio")
        }
        session.attach(LiveCapture(device))
        return session
    }

    static func check(sampleRate: Double) throws(TajweedError) {
        guard Double(Int(sampleRate)) == sampleRate, SampleRateConverter.rates.contains(Int(sampleRate)) else {
            let rates = SampleRateConverter.rates.sorted().map(String.init).joined(separator: ", ")
            throw .argument("sample rate \(sampleRate) Hz; the SDK takes \(rates) Hz")
        }
    }

    /// `endOnSilenceMs` is off (nil or 0) or 500 to 60000.
    static func check(endOnSilenceMs ms: Int?) throws(TajweedError) {
        let range = SpeechTracker.windowRangeMs
        if let ms, ms != 0, !range.contains(ms) {
            throw .argument("endOnSilenceMs \(ms) is not \(range.lowerBound) to \(range.upperBound) (0 or nil turns it off)")
        }
    }

    /// The context in force when the app names none: the signed config's `inference.context` when the model has it,
    /// else the manifest's default.
    static func defaultContext(_ folder: ModelFolder) -> String {
        let config = QuranLab.cloud?.currentConfig?.inferenceContext
        if let config, folder.manifest.contexts.contains(config) { return config }
        return folder.manifest.defaultContext
    }

    private func release(_ token: UUID) {
        state.withLock { if $0.open == token { $0.open = nil } }
    }

    /// The heads a Session's options name: every name a head of the model, and at least one.
    static func selection(_ heads: [String]) throws(TajweedError) -> Set<HeadID> {
        var selection = Set<HeadID>()
        for name in heads {
            guard let h = HeadID(rawValue: name) else { throw .argument("\(name) is not a head of the model") }
            selection.insert(h)
        }
        guard !selection.isEmpty else { throw .argument("heads is empty: name at least one head") }
        return selection
    }

    /// The folder with the files of `context`: the Model's own when they are there, else fetched now into the same
    /// folder (another context's files come on first use). A fetch that fails is the app's error as a model call's
    ///. Tried before (to 4.0.1): a fetch
    /// that was put off (waiting for Wi-Fi, or no answer) was `model_missing`.
    private func files(for context: String) async throws(TajweedError) -> ModelFolder {
        let f = folder
        if f.isUsable(context: context) { return f }
        let missing = RecognizerError.modelMissing("the files of \(context) are not in the folder")
        guard client != nil else { throw TajweedError(from: missing, stage: "model_open") }
        let fetched: ModelFolder
        if let m = try? await ModelStore.standard.resolve(f.id, sources: [.cache], context: context) {
            // this Client's own copy has them (another Model of it fetched them)
            fetched = m
        } else {
            guard let cloud = QuranLab.cloud else { throw TajweedError(from: missing, stage: "model_open") }
            let outcome = await cloud.install(f.id, context: context, activate: true)
            fetched = try await TajweedClient.installed(outcome, cloud: cloud, id: f.id, context: context,
                                                       local: .modelMissing("the files of \(context) are not on this device yet"))
        }
        state.withLock { (s: inout State) in
            s.folder = fetched
            s.recognizer = nil
            s.reference = nil
        }
        return fetched
    }

    /// The engine for a context, backend choice and heads on `folder` (which has the context's files: `files(for:)`).
    private func engine(_ folder: ModelFolder, context: String, backend: TajweedSessionOptions.Backend,
                        selection: Set<HeadID>) throws(RecognizerError) -> TajweedRecognizer {
        try recognizer(folder, context: context, backend: backend, selection: selection)
    }

    /// Warms the engine for the default Session (the first take then starts at once).
    func warm() async throws(TajweedError) {
        let f = folder
        let context = Self.defaultContext(f)
        guard f.isUsable(context: context) else { return }
        let selection = Set(TajweedSessionOptions.defaultHeads.compactMap { HeadID(rawValue: $0) })
        do throws(RecognizerError) {
            let r = try recognizer(f, context: context, backend: .auto, selection: selection)
            try await ProtectedRuntime.asyncOpen(f, context: context) { () async throws(RecognizerError) in try await r.prepare() }
        } catch {
            throw TajweedError(from: error, stage: "model_open")
        }
    }

    /// Prepares the Neural Engine's build for `context` (nil: the default context) now and waits for it (4.0.0, as Apple 3.1.5): the
    /// download (on whatever network the device has), the compile, the test against the CPU engine, then the build loaded and warm,
    /// so the next Session with `backend: .auto` runs on it from its first chunk. A build promoted at an earlier launch
    /// is loaded and warmed again (no test). `again: true` first forgets this device's verdict on the build (a failure,
    /// a demotion, a promotion) and prepares it from the start: the way to ask for it again after a failure.
    ///
    /// The preparation also runs by itself in the background (the first `.auto` engine of a launch starts it after the
    /// first take or 20 s without one); a process that ends during it simply goes on with it at a later launch. Call
    /// this when the app needs the Neural Engine at a known point and wants to wait for it (`prepare(options:)` waits
    /// for the engine of given options). Returns `backend` as it stands when the build is ready, the
    /// preparation stopped (`demoted` with a reason, or `cpu` while it waits for power, a cooler device or a
    /// backoff), or `timeout` seconds passed; after a timeout the preparation goes on in the background. Throws
    /// `session_open` while a Session is open. Never needed for correctness: the CPU engine serves every take.
    /// SDK 4.0.5: an engine of `backend: .cpu` also starts the default build's preparation in the background, and
    /// keeps running its own takes on the CPU engine. SDK 4.1.1: with `TajweedClientOptions.accelerator` false it
    /// prepares nothing and returns `cpu` at once.
    public func prepareAccelerator(context: String? = nil, again: Bool = false, timeout: Double = 300) async throws(TajweedError) -> TajweedBackend {
        guard state.withLock({ $0.open }) == nil else { throw TajweedError(.sessionOpen) }
        var f = folder
        let ctx = context ?? Self.defaultContext(f)
        guard f.manifest.contexts.contains(ctx) else {
            throw .argument("context \(ctx) is not one of \(f.manifest.contexts.joined(separator: ", "))")
        }
        let selection = Set(TajweedSessionOptions.defaultHeads.compactMap { HeadID(rawValue: $0) })
        f = try await files(for: ctx)
        do throws(RecognizerError) {
            let r = try recognizer(f, context: ctx, backend: .auto, selection: selection)
            return try await ProtectedRuntime.asyncOpen(f, context: ctx) { () async throws(RecognizerError) -> TajweedBackend in
                try await r.prepare()
                return await r.prepareAcceleratorNow(again: again, timeout: timeout)
            }
        } catch {
            throw TajweedError(from: error, stage: "accelerator")
        }
    }

    /// The CoreML build a Session's `backend` names: the compact one for `coremlCompact`; nil when it names none (the
    /// Session then gets the fp16 build).
    static func namedCompact(_ backend: TajweedSessionOptions.Backend) -> Bool? { backend == .coremlCompact ? true : nil }

    /// The recognizer for a context, backend choice and head selection: the one the Model holds when it matches, else
    /// a new one in its place (one engine at a time).
    private func recognizer(_ folder: ModelFolder, context: String, backend: TajweedSessionOptions.Backend,
                            selection: Set<HeadID>) throws(RecognizerError) -> TajweedRecognizer {
        let key = "\(folder.directory.path)|\(context)|\(backend.rawValue)|" + selection.map(\.rawValue).sorted().joined(separator: ",")
        if let r = state.withLock({ (s: inout State) -> TajweedRecognizer? in s.recognizerKey == key ? s.recognizer : nil }) { return r }
        // the old engine goes before the new one opens; its warm build stays (`State.warm`)
        state.withLock { (s: inout State) in
            if let c = s.recognizer?.acceleratorControllerNow { s.warm = c }
            s.recognizer = nil
        }
        let r = try TajweedRecognizer(model: folder, context: context, backend: backend == .cpu ? .exact : .automatic,
                                      heads: HeadSelection(selection), compact: Self.namedCompact(backend))
        state.withLock { (s: inout State) in
            s.recognizer = r
            s.recognizerKey = key
            s.recognizerContext = context
        }
        return r
    }

    /// Starts a take: checks the options, claims the Model's one open Session, fetches the context's files when they
    /// are not on disk yet, and opens the take on the engine.
    private func start(_ options: TajweedSessionOptions, pushed: Bool) async throws(TajweedError) -> TajweedSession {
        let selection = try Self.selection(options.heads)
        guard (0...38).contains(options.topK) else { throw .argument("topK \(options.topK) is not 0 to 38") }
        try Self.check(endOnSilenceMs: options.endOnSilenceMs)
        let token = UUID()
        enum Claim { case closed, busy, claimed }
        let claim = state.withLock { (s: inout State) -> Claim in
            if s.closed { return .closed }
            if s.open != nil { return .busy }
            s.open = token
            return .claimed
        }
        switch claim {
        case .closed: throw TajweedError(.modelMissing, ["detail": "this TajweedModel was closed"])
        case .busy: throw TajweedError(.sessionOpen)
        case .claimed: break
        }
        do throws(TajweedError) {
            return try await open(options, selection: selection, pushed: pushed, token: token)
        } catch {
            release(token)
            throw error
        }
    }

    private func open(_ options: TajweedSessionOptions, selection: Set<HeadID>, pushed: Bool,
                      token: UUID) async throws(TajweedError) -> TajweedSession {
        let known = folder
        let context = options.context ?? Self.defaultContext(known)
        guard known.manifest.contexts.contains(context) else {
            throw .argument("context \(context) is not one of \(known.manifest.contexts.joined(separator: ", "))")
        }
        let f = try await files(for: context)
        do throws(RecognizerError) {
            let r = try engine(f, context: context, backend: options.backend, selection: selection)
            try await ProtectedRuntime.asyncOpen(f, context: context) { () async throws(RecognizerError) in try await r.startTake() }
            let backend = await r.backendNow
            let bounds = state.withLock { $0.bounds }
            return TajweedSession(recognizer: r, vocabulary: f.vocabulary, selection: selection, options: options, backend: backend,
                                  pushed: pushed, bounds: bounds, onEnd: { [weak self] in self?.release(token) })
        } catch {
            throw TajweedError(from: error, stage: "model_open")
        }
    }
}

/// The model's vocabulary (tokens.txt).
public struct TajweedTokens: Sendable, Hashable {
    let vocabulary: Vocabulary

    public var count: Int { vocabulary.count }
    /// The id of the CTC blank (0).
    public var blank: Int { vocabulary.blank }
    /// The id of the word bar `|`, or nil when the vocabulary has none.
    public var wordBar: Int? { vocabulary.symbols.firstIndex(of: "|") }
    /// The name of a token id; `"?"` outside the vocabulary.
    public func name(_ id: Int) -> String { vocabulary.symbol(id) }
    /// The id of a token name.
    public func id(_ name: String) -> Int? { vocabulary.symbols.firstIndex(of: name) }
}

/// calibration.json exactly as the model ships it (format `quranlab.tajweed-calibration/1`): the thresholds and
/// weights Quran Lab measured for this model, for an app's own judge. The SDK reads none of it.
public struct TajweedCalibration: Sendable, Hashable {
    /// The file's bytes as shipped.
    public let data: Data
    /// The file's SHA-256 from the signed manifest (lower-case hex).
    public let sha256: String
    let root: JSONValue

    init?(_ folder: ModelFolder) {
        guard folder.verifiedFiles.contains("calibration.json"),
              let data = try? Data(contentsOf: folder.directory.appendingPathComponent("calibration.json")),
              let root = JSONValue(data: data) else { return nil }
        self.data = data
        self.root = root
        sha256 = folder.manifest.file(local: "calibration.json")?.localSHA256 ?? ""
    }

    public var format: String { root["format"]?.string ?? "" }
    public var modelID: String { root["model_id"]?.string ?? "" }
    /// The SHA-256 of the tokens.txt the numbers belong to.
    public var tokensSHA256: String { root["tokens_sha256"]?.string ?? "" }
    public var defaultContext: String { root["default_context"]?.string ?? "" }
    public var defaultPreset: String { root["default_preset"]?.string ?? "" }
    public var contexts: [String] { (root["contexts"]?.object.map { Array($0.keys) } ?? []).sorted() }
    /// The site classes (`vowel_sub`, `cons_sub`, ...).
    public var classes: [String] { root["classes"]?.array?.compactMap(\.string) ?? [] }
    /// The preset names (`strict`, `balanced`, `sensitive`, `very_sensitive`).
    public var presets: [String] { (root["presets"]?.object.map { Array($0.keys) } ?? []).sorted() }

    /// The threshold in nats of a site class at a preset: `contexts.<context>.sites.<class>.thresholds.<preset>`.
    public func threshold(context: String, class cls: String, preset: String) -> Double? {
        number("contexts", context, "sites", cls, "thresholds", preset)
    }

    /// `validated`, `experimental` or `off` for a site class: `contexts.<context>.sites.<class>.status`.
    public func status(context: String, class cls: String) -> String? {
        string("contexts", context, "sites", cls, "status")
    }

    /// The fusion weight `a` of a class (its own, else the context's default): `contexts.<context>.fusion.a`.
    public func fusionWeight(context: String, class cls: String) -> Double? {
        number("contexts", context, "fusion", "a", cls) ?? number("contexts", context, "fusion", "a", "default")
    }

    /// Any number of the file by its path of keys, for the fields without an accessor (`madd.cuts`, `qalqalah.tau`,
    /// `gemination.tau`, `word`): `number("contexts", "c16_l64", "qalqalah", "tau")`.
    public func number(_ path: String...) -> Double? { value(path)?.number }

    /// Any string of the file by its path of keys.
    public func string(_ path: String...) -> String? { value(path)?.string }

    private func value(_ path: [String]) -> JSONValue? {
        var v: JSONValue? = root
        for k in path { v = v?[k] }
        return v
    }
}

/// The expected units of each ayah, as data: a lookup by surah and ayah. The SDK never aligns them, never compares
/// them with a take and never reads them itself.
public struct TajweedReference: Sendable {
    let table: any ReferenceTable

    /// Whether the table is on this device.
    public var isDownloaded: Bool { table.isDownloaded }

    /// Downloads and verifies the reference data, once. Later calls return at once. SDK 4.1.0: the public reference
    /// pack the config names (about 1 MB), kept on the device for every model and build and kept when models are
    /// removed; with no pack named, the build's own table as before. SDK 4.1.1: the build's own table is installed
    /// between takes, so with a take running on the model for more than 10 s the call throws `session_open` (to 4.1.0
    /// `download_failed`); what it downloaded is kept, and a call after the take installs it at once.
    public func fetch() async throws(TajweedError) { try await table.fetch() }

    /// The unit ids of an ayah and the index of the first unit of each word. Throws `reference_missing` before
    /// `fetch()`, and `invalid_argument` for a surah or ayah that does not exist.
    public func units(surah: Int, ayah: Int) throws(TajweedError) -> (units: [Int], wordStarts: [Int]) {
        try table.units(surah: surah, ayah: ayah)
    }

    /// SDK 4.1.0: the ayah's phonetic words, in order: each with its units, what the reference expects at each unit, its
    /// madd entries and every legal form of it. Read from the reference pack with no lease and no network; the first call
    /// reads a few megabytes, so call it off the main thread. `reference_missing` before `fetch()` (its cause says why),
    /// `invalid_argument` for a surah or ayah that does not exist. Data for the app's own judge: the SDK never compares
    /// it with what was heard.
    public func words(surah: Int, ayah: Int) throws(TajweedError) -> [TajweedReferenceWord] {
        try table.words(surah: surah, ayah: ayah)
    }

    /// SDK 4.1.0: the forms read in wasl across the ayah's two boundaries (the first word's from the previous ayah, the
    /// last word's into the next), as in `words`.
    public func crossAyah(surah: Int, ayah: Int) throws(TajweedError) -> TajweedReferenceCrossAyah {
        try table.crossAyah(surah: surah, ayah: ayah)
    }

    /// SDK 4.1.0: the names of the khilaf readings (wajh) the forms of `words` name, in id order.
    public func names() throws(TajweedError) -> [String] { try table.names() }
}

/// Where a Model's reference table comes from.
protocol ReferenceTable: Sendable {
    var isDownloaded: Bool { get }
    func fetch() async throws(TajweedError)
    func units(surah: Int, ayah: Int) throws(TajweedError) -> (units: [Int], wordStarts: [Int])
    func words(surah: Int, ayah: Int) throws(TajweedError) -> [TajweedReferenceWord]
    func crossAyah(surah: Int, ayah: Int) throws(TajweedError) -> TajweedReferenceCrossAyah
    func names() throws(TajweedError) -> [String]
}

/// A short recitation that ships with the model, for running without a microphone.
public struct TajweedClip: Sendable, Hashable {
    static let sampleRate = 16_000.0

    public let name: String
    /// `clean`, or `planted` for a clip with a deliberate mistake in it.
    public let kind: String
    let samples: [Float]

    public var durationMs: Int { Int((Double(samples.count) / Self.sampleRate * 1000).rounded()) }
}

/// Feeds a clip or samples into a take in pieces of 100 ms, then ends it.
final class ClipSource: SessionSource {
    private let task = Locked<Task<Void, Never>?>(nil)

    func start(samples: [Float], rate: Double, pace: TajweedSessionOptions.Pace, session: TajweedSession) {
        let t = Task.detached(priority: .userInitiated) {
            let piece = max(1, Int(rate / 10))
            let began = Date()
            var at = 0
            while at < samples.count, !Task.isCancelled {
                let end = min(samples.count, at + piece)
                session.feed(Array(samples[at..<end]), rate: rate, fast: pace == .fast)
                at = end
                if pace == .realTime {
                    // the wall clock catches up with the audio handed over
                    let ahead = Double(at) / rate - Date().timeIntervalSince(began)
                    if ahead > 0 { try? await Task.sleep(nanoseconds: UInt64(ahead * 1_000_000_000)) }
                }
            }
            if !Task.isCancelled { session.end(.sourceEnd) }
        }
        task.withLock { $0 = t }
    }

    func stop() {
        task.withLock { (t: inout Task<Void, Never>?) in
            t?.cancel()
            t = nil
        }
    }
}

/// 4.0.1: the folders in use in this process, so that removing another model id's files
/// (`ModelStore.removeOtherModels`) never takes one: the folder of every Model that is open (made and not closed),
/// and the folder of the model id a Client is opening or downloading (`TajweedClient.model`, `prefetch`), from
/// before it picks the folder until the Model holds it.
enum ModelsInUse {
    private static let models = Locked<[ObjectIdentifier: URL]>([:])
    private static let opening = Locked<[UUID: URL]>([:])

    static func add(_ model: TajweedModel, _ folder: URL) { models.withLock { $0[ObjectIdentifier(model)] = folder } }
    static func remove(_ model: TajweedModel) { models.withLock { $0[ObjectIdentifier(model)] = nil } }
    /// A Client opens or downloads the model whose files are in `folder` (its id's folder in the store), until `release`.
    static func hold(_ token: UUID, _ folder: URL) { opening.withLock { $0[token] = folder } }
    static func release(_ token: UUID) { opening.withLock { $0[token] = nil } }
    static var all: [URL] { models.withLock { Array($0.values) } + opening.withLock { Array($0.values) } }
}
