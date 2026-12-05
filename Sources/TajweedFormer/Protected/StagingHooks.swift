#if DEBUG
import Foundation

/// Hooks for the fault runs of a hosted test and for the tests that stand loopback servers in for
/// Quran Lab's hosts, in debug builds only: a release build compiles none of this, so no shipped binary can set them.
/// Internal, reached by a test through `@testable import`.
enum StagingHooks {
    /// Hosts, besides Quran Lab's own, whose https model folder `ProtectedRuntime.acceptedBase` takes from a lease
    /// answer (a test CDN). Empty by default.
    static let baseHosts = Locked<Set<String>>([])
    /// The clocks the next Client's protected runtime judges its lease by (a test moves them past `exp`). Nil by
    /// default: the system's clocks.
    static let clocks = Locked<(any CoreClocks)?>(nil)
    /// SDK 4.0.1 (section 28): where a host NAME of a role is asked instead of `https://<name>`, for the tests that
    /// stand loopback servers in for Quran Lab's hosts (a config's endpoints name hosts, never origins). Empty by
    /// default; a release build has no such map.
    static let hostOrigins = Locked<[String: URL]>([:])
    /// SDK 4.0.1: the proxy the next Client's foreground session goes through (`connectionProxyDictionary`,
    /// e.g. an HTTPS CONNECT proxy on the loopback that refuses the primary hosts), for a hosted test that runs the
    /// real SDK against Quran Lab's servers with some hosts unreachable for the test process only. Nil by default: the
    /// system's proxy settings. Background sessions are not changed.
    static let connectionProxy = Locked<[String: any Sendable]?>(nil)
    /// SDK 4.0.2: the Core's part of a model install, for the tests that run an install and a Session through the
    /// public Client (no stub server can give a lease the Core accepts): the lease answer of a build, each file's
    /// install to its device form, and whether the lease in force allows accelerator programs. Nil by default: the
    /// Core.
    static let core = Locked<CoreStandIn?>(nil)
    /// Tests only (SDK 4.0.2): told right before a lease the Core accepted is stored (`storeLease`), so a test can hold
    /// that store while a stop arrives.
    static let beforeLeaseStore = Locked<(@Sendable () -> Void)?>(nil)
    /// Tests only (SDK 4.1.0): this many model opens are refused as the Core refuses one under another build's lease
    /// (`QLC_E_LEASE`, `QLC_D_LEASE_KEY_ID`), before the Core is asked: the test release holds one build's lease only,
    /// so a real refusal of that kind cannot be made with it.
    static let refuseOpens = Locked(0)
    /// Tests only (SDK 4.1.0): told right after a trial open opened the build's model, before it runs a chunk
    /// (`ProtectedRuntime.trialOpen`), on the trial's thread.
    static let trialOpened = Locked<(@Sendable () -> Void)?>(nil)
    /// Tests only (SDK 4.1.0): the Core's status of every feed of the Neural Engine's stream into the recited journal.
    static let acceleratorFeeds = Locked<[Int32]>([])
    /// Tests only (SDK 4.1.0): the builds a stand-in for the Core leased (`ensureLease`), whose leases count as kept for a
    /// window's start.
    static let standInLeased = Locked<Set<String>>([])
    /// Tests only (SDK 4.1.0, contract 1.23.3): the builds whose last lease the stand-in refused outside a window (the build
    /// in use's row of failed attempts), for `ProtectedRuntime.cannotBeLeased`.
    static let standInRefused = Locked<Set<String>>([])
    /// Tests only (SDK 4.1.0): the order of a take start's awaits (`TajweedRecognizer.startTake`).
    static let takeStartSteps = Locked<[String]>([])
}

/// What `StagingHooks.core` stands in for (`ProtectedRuntime.ensureLease`, `install`, `acceleratorAllowed`).
/// (untyped throws: a typed-throws function type as a generic argument needs iOS 18 / macOS 15 at run time)
struct CoreStandIn: Sendable {
    var lease: @Sendable (_ manifest: ModelManifest) async throws -> LeaseRecord
    var install: @Sendable (_ manifest: ModelManifest, _ decodedPath: String, _ folder: URL) throws -> Void
    var acceleratorAllowed: @Sendable () -> Bool? = { nil }
    /// SDK 4.0.5: the lease in force for a build, read with no request (`ProtectedRuntime.leaseInForce`); none by default,
    /// so a resume asks its lease beside its first request.
    var inForce: @Sendable (_ manifest: ModelManifest) -> LeaseRecord? = { _ in nil }
    /// SDK 4.1.0: the trial open of a build before it becomes current (`ProtectedRuntime.trialOpen`); it opens by
    /// default.
    var trialOpen: @Sendable (_ folder: ModelFolder) throws -> Void = { _ in }
    /// SDK 4.1.0: the manifest of the build whose model is open on the Core (`ProtectedRuntime.openManifest`); none by
    /// default.
    var openManifest: @Sendable () -> ModelManifest? = { nil }
    /// SDK 4.1.0: whether a build's lease is to be had with no request (`ProtectedRuntime.keptLeaseValid`),
    /// and its kept lease put back (`restoreCachedLease`, `keptLease`); none by default.
    var kept: @Sendable (_ manifest: ModelManifest) -> Bool = { _ in false }
    var restore: @Sendable (_ manifest: ModelManifest) -> Bool = { _ in false }
}
#endif
