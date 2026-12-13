import CryptoKit
import Foundation

/// The per-app configuration from the API (`GET /v1/config`): which model revision to use (the
/// portal's pin, or the channel's release with a staged rollout), the deny-list and flags. Signed
/// with Ed25519 over the exact body bytes; the SDK refuses one that does not verify or has expired.
struct RemoteConfig: Codable, Sendable, Equatable {
    struct Model: Codable, Sendable, Equatable {
        /// The build: the first 40 hex digits of the SHA-256 of its signed manifest.
        let revision: String
        /// The model version of that build, `4.0.0` (SDK 3.0.0).
        let version: String?
        /// "pin", "stable" or "beta".
        let source: String
        /// The model id (the folder name under sdk/ in the repository), when the server knows it.
        let model_id: String?
        /// The SDK folder inside the repository ("sdk/v3.2"), when the server knows it.
        let folder: String?
        /// SDK 4.0 (18.4.5): the build's key id, its signed manifest's `encryption.key_id`.
        var key_id: String? = nil
    }

    /// The model the server recommends for this app and SDK version: the newest recommended model
    /// whose minimum SDK version this SDK meets, unless the app is pinned.
    struct Recommended: Codable, Sendable, Equatable {
        /// The model repository ("Quran-Lab/zipformer_p-arabic-v3").
        let model: String
        let model_id: String
        let folder: String
        /// The build: the first 40 hex digits of the SHA-256 of its signed manifest.
        let revision: String
        /// The model version of that build, `4.0.0` (SDK 3.0.0).
        let version: String?
        /// "pin", "stable" or "beta".
        let source: String
        /// SDK 4.0 (18.4.5): the build's key id, its signed manifest's `encryption.key_id`.
        var key_id: String? = nil

        var modelID: ModelID { ModelID(model_id, repository: model, folder: folder) }

        /// A config without a folder means `sdk/<model_id>`.
        init(from d: any Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self)
            model = try c.decode(String.self, forKey: .model)
            model_id = try c.decode(String.self, forKey: .model_id)
            revision = try c.decode(String.self, forKey: .revision)
            source = try c.decode(String.self, forKey: .source)
            version = (try? c.decodeIfPresent(String.self, forKey: .version)) ?? nil
            let f = (try? c.decodeIfPresent(String.self, forKey: .folder)) ?? nil
            folder = f.flatMap { $0.isEmpty ? nil : $0 } ?? "sdk/\(model_id)"
            // SDK 4.0: the build's key id (this custom decoder never read it, so the recommended build's manifest was
            // not held to its key id)
            key_id = (try? c.decodeIfPresent(String.self, forKey: .key_id)) ?? nil
        }
    }

    struct DenyRule: Codable, Sendable, Equatable {
        let platform: String
        let os_version: String
        let device_class: String
        let sdk_version: String
        let model_revision: String
        /// "exact" or "neuralEngine".
        let backend_forced: String
        let reason: String?
    }

    struct Flags: Codable, Sendable, Equatable {
        var analytics: Bool
        var issues: Bool
        /// Quran Lab's incident switch for sharing: for everyone, or for a platform not offered yet; never a decision
        /// about one app. Off: nothing is asked and nothing is uploaded.
        var contributions: Bool
        /// Per platform: `off`, `capped` or `attested` (who may upload shared sessions).
        var upload_trust: [String: String]?
        /// 2.0.3: how long a shared recording stays open for the next take, in ms. A whole number 0 to 60000 (SDK 4.0,
        /// section 23; 3.x: 0 to 10000); absent or anything else 3000; 0 never joins takes.
        var share_join_ms: Int
        /// SDK 4.0: the recited detector runs (absent or true), or only the app's reports count.
        var recited: Bool
        /// The detector's copy exception for another surah on a continuation (absent or true: on).
        var recited_twins: Bool
        /// SDK 4.0 (17.8, 17.9): groups of the automatic counters switched off (`false`); absent or true is on.
        var metrics: [String: Bool]?
        /// SDK 4.0 (SHARING_40.md 19.3): a shared recording captured at a rate other than 48000 goes as Ogg FLAC at that
        /// rate (`ShareCodec`). Only a literal true turns it on; absent or anything else is Opus as section 10.
        var share_flac: Bool = false
        /// SDK 4.0 (as Android): the speedup (CPU median chunk time / accelerator median) a Neural Engine build needs to
        /// be promoted after its golden test; nil or below 1.0 is 1.0 (`PromotionPolicy.minSpeedup`).
        var accel_min_speedup: Double?
        /// SDK 4.0.5: the switch of two hosts for one model file. Absent or malformed: share
        /// 0 (every trigger is counted, nothing acts) and no host named.
        var download_split: DownloadSplit = DownloadSplit()
        /// SDK 4.0.5: live promotion, as it came. Only a literal false turns it off (`livePromotion`);
        /// the server sends it only as false, and leaves it out otherwise.
        var live_promotion: JSONValue?

        /// Whether a take on the CPU engine may move to the accelerator during the take.
        var livePromotion: Bool { LivePromotion.configOn(live_promotion) }

        /// 3.1.5 (SPEC 16.4): whether a background transfer of a model file sends `x-qlab-key` beside the app
        /// token. True when absent or not a boolean. Requests the app makes itself always send both.
        var model_requests_key_in_background: Bool

        init(analytics: Bool = true, issues: Bool = true, contributions: Bool = true, upload_trust: [String: String]? = nil,
                    share_join_ms: Int = 3000, recited: Bool = true, recited_twins: Bool = true,
                    model_requests_key_in_background: Bool = true) {
            self.recited = recited
            self.recited_twins = recited_twins
            self.analytics = analytics
            self.issues = issues
            self.contributions = contributions
            self.upload_trust = upload_trust
            self.share_join_ms = share_join_ms
            self.model_requests_key_in_background = model_requests_key_in_background
        }

        init(from d: any Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self)
            analytics = try c.decodeIfPresent(Bool.self, forKey: .analytics) ?? true
            issues = try c.decodeIfPresent(Bool.self, forKey: .issues) ?? true
            // absent: not offered (only Quran Lab's literal true offers sharing, 2.0.1)
            contributions = try c.decodeIfPresent(Bool.self, forKey: .contributions) ?? false
            upload_trust = try? c.decodeIfPresent([String: String].self, forKey: .upload_trust)
            // any JSON type is read (a string, a boolean or a fraction is the default), never failing the config
            let window: JSONValue? = try? c.decodeIfPresent(JSONValue.self, forKey: .share_join_ms)
            share_join_ms = TakeJoin.window(window)
            // only a literal false turns them off
            recited = ((try? c.decodeIfPresent(Bool.self, forKey: .recited)) ?? nil) ?? true
            recited_twins = ((try? c.decodeIfPresent(Bool.self, forKey: .recited_twins)) ?? nil) ?? true
            metrics = (try? c.decodeIfPresent([String: Bool].self, forKey: .metrics)) ?? nil
            share_flac = ((try? c.decodeIfPresent(Bool.self, forKey: .share_flac)) ?? nil) ?? false
            accel_min_speedup = (try? c.decodeIfPresent(Double.self, forKey: .accel_min_speedup)) ?? nil
            // any JSON is read, never failing the config (35.2: a malformed switch is share 0)
            download_split = DownloadSplit(((try? c.decodeIfPresent(JSONValue.self, forKey: .download_split)) ?? nil) ?? .null)
            // any JSON value is kept (a string "false" or a 0 is on), never failing the config
            live_promotion = (try? c.decodeIfPresent(JSONValue.self, forKey: .live_promotion)) ?? nil
            let key: Bool? = try? c.decodeIfPresent(Bool.self, forKey: .model_requests_key_in_background)
            model_requests_key_in_background = key ?? true
        }
    }

    let v: Int
    let app: String
    let channel: String
    let issued_at: Int
    let expires_at: Int
    /// Keyed by model repository ("Quran-Lab/zipformer_p-arabic-v3").
    let models: [String: Model]
    let denylist: [DenyRule]
    let flags: Flags
    /// Absent in configs from servers before recommendations, and null when no model fits.
    let recommended: Recommended?
    /// SDK 3.0.0: `{"context": "c16_l64"}`, the response time the app's developer chose on sdk.quranlab.ai. Read it
    /// with `inferenceContext`: anything but an object with a string is ignored, never failing the config.
    let inference: JSONValue?
    /// With a pinned model version the server could not serve: `{"version", "status": "unavailable"}`.
    let pin: JSONValue?
    /// SDK 4.0: when the SDK asks a learner to share, at the top level (never in `flags`), as it came:
    /// read field by field with `ShareAsk.Config.resolve`, so nothing in it can fail the config. Absent: the defaults.
    var share_ask: JSONValue? = nil
    /// SDK 4.0.1 (section 28.2): the hosts of the `api` and `models` roles while this config is in force, as it came
    /// (`Endpoints.roleList` reads it; nothing in it can fail the config). Absent: the built-in hosts.
    var endpoints: JSONValue? = nil
    /// SDK 4.0.5: "required" where this install's lease needs attestation (a strict
    /// app, or the platform's attested trust); absent elsewhere. As it came: anything but that string is absent, never a
    /// failed config.
    var attest: JSONValue? = nil
    /// SDK 4.1.0: the reference data's public pack, as it came: read field by field (`referencePack`), so
    /// nothing in it can fail the config. Absent, or any field missing or malformed: the config names no pack.
    var reference: JSONValue? = nil

    /// 43.3: the pack this config names, when every field is present and well formed.
    var referencePack: ReferencePack? { ReferencePack(reference) }

    /// 40.2 item 1: the install attests before it leases (else it leases at once and attests in the background).
    var attestRequired: Bool { attest?.string == "required" }

    /// The context the config names, when it names one.
    var inferenceContext: String? { inference?.object?["context"]?.string }

    /// The pinned version the server could not serve (its normal choice stands), when the config says so.
    var pinUnavailable: String? {
        guard let p = pin?.object, p["status"]?.string == "unavailable" else { return nil }
        return p["version"]?.string
    }

    /// Which context a Session runs: the app's choice (it must be one of the model's, else `invalidArgument`), else
    /// the config's `inference.context` when the model has it, else the manifest's default.
    static func context(app: String?, config: RemoteConfig?, contexts: [String], defaultContext: String) throws(RecognizerError) -> String {
        try context(app: app, inference: config?.inferenceContext, contexts: contexts, defaultContext: defaultContext).context
    }

    static func context(app: String?, inference: String?, contexts: [String],
                        defaultContext: String) throws(RecognizerError) -> (context: String, source: String) {
        if let app {
            guard contexts.contains(app) else {
                throw .invalidArgument("context \(app) is not one of \(contexts.joined(separator: ", "))")
            }
            return (app, "app")
        }
        if let inference, contexts.contains(inference) { return (inference, "config") }
        return (defaultContext, "manifest")
    }
    /// A model base older configs carried. SDK 4.0 never uses it, whatever it holds (the 4.0 config names none): the
    /// manifest is read under Quran Lab's CDN (`ModelHost.manifestBase`), and the build's files only where the lease
    /// answer says. Decoded as any JSON so that an older config still verifies.
    let base: JSONValue?
    /// 2.0.1: rules that keep one accelerator off on matching devices (read with `accelDenyRules`; a malformed rule is
    /// skipped on its own, never the config).
    let accel_deny: JSONValue?

    /// One `accel_deny` rule: patterns (`*`, `prefix*` or exact) by field; an optional field absent matches anything.
    struct AccelDenyRule: Sendable, Equatable {
        let patterns: [String: String]
        /// Unix seconds after which the rule is ignored.
        let until: Double?
        let reason: String?

        static let required = ["platform", "os_version", "device_class", "accelerator", "model_revision", "sdk_version"]
        static let optional = ["os_build", "device_model", "chip", "delegate"]

        /// Whether the rule matches `values` (the incident-report values) for an accelerator of `kind` (`ane`, `gpu`,
        /// `npu`) at `now`. A device without a value for a field the rule names (Apple has no delegate) matches only `*`.
        func matches(_ values: [String: String], kind: String, now: Date = Date()) -> Bool {
            if let until, now.timeIntervalSince1970 >= until { return false }
            for (field, pattern) in patterns {
                let v = field == "accelerator" ? kind : (values[field] ?? "")
                if !RemoteConfig.match(pattern, v) { return false }
            }
            return true
        }
    }

    /// The well-formed `accel_deny` rules, in order.
    var accelDenyRules: [AccelDenyRule] {
        guard let list = accel_deny?.array else { return [] }
        var out: [AccelDenyRule] = []
        rules: for r in list {
            guard let o = r.object else { continue }
            var p: [String: String] = [:]
            for f in AccelDenyRule.required {
                guard let s = o[f]?.string, !s.isEmpty else { continue rules }
                p[f] = s
            }
            for f in AccelDenyRule.optional {
                guard let v = o[f] else { continue }
                guard let s = v.string, !s.isEmpty else { continue rules }
                p[f] = s
            }
            var until: Double?
            if let u = o["until"] {
                guard let n = u.number, n.isFinite else { continue rules }
                until = n
            }
            if let reason = o["reason"], reason.string == nil { continue rules }
            out.append(AccelDenyRule(patterns: p, until: until, reason: o["reason"]?.string))
        }
        return out
    }

    /// The first `accel_deny` rule matching this device and accelerator kind now, if any.
    func accelDenyRule(values: [String: String], kind: String, now: Date = Date()) -> AccelDenyRule? {
        accelDenyRules.first { $0.matches(values, kind: kind, now: now) }
    }

    var expiresAt: Date { Date(timeIntervalSince1970: TimeInterval(expires_at)) }

    /// `flags.upload_trust` by platform.
    var uploadTrust: [String: String] { flags.upload_trust ?? [:] }

    /// The deny-list rule matching this install, if any. Patterns are "*", a prefix ending in "*",
    /// or an exact value, as on the server.
    func denyRule(platform: String, osVersion: String, deviceClass: String, sdkVersion: String,
                         modelRevision: String) -> DenyRule? {
        denylist.first { r in
            Self.match(r.platform, platform) && Self.match(r.os_version, osVersion)
                && Self.match(r.device_class, deviceClass) && Self.match(r.sdk_version, sdkVersion)
                && Self.match(r.model_revision, modelRevision)
        }
    }

    static func match(_ pattern: String, _ value: String) -> Bool {
        if pattern == "*" { return true }
        if pattern.hasSuffix("*") { return value.hasPrefix(String(pattern.dropLast())) }
        return pattern == value
    }
}

/// Checks a config response's signature: the header `x-qlab-signature: ed25519=<base64url>` over
/// the body bytes exactly as received, with the key named by `x-qlab-key-id` (the first 8 bytes of
/// SHA-256 of the raw public key, hex) among the trusted ones.
struct ConfigVerifier: Sendable {
    let trustedKeys: [Data]

    static func keyID(_ raw: Data) -> String { Data(SHA256.hash(data: raw).prefix(8)).hex }

    func verify(body: Data, signature header: String?, keyID: String?, now: Date = Date()) throws(CloudError) -> RemoteConfig {
        guard let header, header.hasPrefix("ed25519="), let sig = Data(base64URL: String(header.dropFirst(8))) else {
            throw .invalid("config is not signed")
        }
        // the key id must name one of the keys compiled into the SDK: an unknown kid is refused
        let candidates = trustedKeys.filter { Self.keyID($0) == keyID }
        let ok = candidates.contains { raw in
            (try? Curve25519.Signing.PublicKey(rawRepresentation: raw))?.isValidSignature(sig, for: body) == true
        }
        guard ok else { throw .invalid("config signature does not verify") }
        let cfg: RemoteConfig
        do {
            cfg = try JSONDecoder().decode(RemoteConfig.self, from: body)
        } catch {
            throw .invalid("config does not parse: \(error)")
        }
        guard cfg.v == 1 else { throw .invalid("config version \(cfg.v)") }
        guard cfg.expiresAt > now else { throw .invalid("config expired") }
        return cfg
    }
}

/// Fetches, verifies and keeps the config. The last verified response is kept on disk (body and
/// signature, re-verified when read), so an offline launch still honours the deny-list until the
/// config expires.
final class ConfigStore: Sendable {
    struct Saved: Codable {
        let body: Data
        let signature: String
        let keyID: String?
        var etag: String?
        /// The pin the body was asked with (a body asked with another pin is not confirmed by its ETag).
        var pin: String?
        /// SDK 4.1.1: the developer key the body was asked under (`KeyBuilds.tag`). Nil: written by an
        /// SDK before 4.1.1, and the key that owns it is the stored token's, else the Client's own (`stateOwner`).
        var key: String? = nil
    }

    private let file: JSONFile<Saved>
    private let bucketFile: URL
    private let verifier: ConfigVerifier
    private let state = Locked<RemoteConfig?>(nil)
    /// SDK 4.1.1: the key this store's Client asks under (`KeyBuilds.tag`); nil: a store of no key,
    /// which reads whatever is stored, as before 4.1.1.
    let key: String?
    /// The key that owns the state the Client found in its storage folder when it was made: the stored config's key, else
    /// (written before 4.1.1) the key the stored token named then, else the Client's own (`KeyBuilds.owner`). The
    /// current-build records and the remembered refusal an earlier SDK wrote with no key are that key's.
    let stateOwner: String?
    /// The model version the config request pins (`model_version`), when the app pinned one.
    private let pinned = Locked<String?>(nil)

    /// The model version the app pinned, when it pinned one.
    var pinnedVersion: String? { pinned.withLock { $0 } }

    /// Sets the pin; true when it changed.
    func pin(_ version: String?) -> Bool {
        pinned.withLock { (p: inout String?) -> Bool in
            defer { p = version }
            return p != version
        }
    }
    /// When the config was last fetched (or confirmed by a 304) in this process.
    let lastFetch = Locked<Date?>(nil)

    /// Section 27 (SDK 4.0.1): `app_version` and `app_build` of every config request, percent-encoded, read once
    /// when the Client is made (an app's version does not change while its process runs).
    let appParameters: [URLQueryItem]

    /// Section 27.1: the value cleaned by the one rule (`AppIdentity.cleaned`: ASCII `0-9 A-Z a-z . + -` only, the leading
    /// `.`, `+` and `-` dropped, at most 32), nil when it is not known (absent, nothing left, or `"0"`).
    static func appValue(_ raw: String?) -> String? {
        let cleaned = AppIdentity.cleaned(raw)
        return cleaned.isEmpty || cleaned == "0" ? nil : cleaned
    }

    /// `app_version` then `app_build`, each left out when not known; a `+` sent as `%2B` (a bare `+` in a query reads
    /// as a space).
    static func appParameters(_ app: AppIdentity?) -> [URLQueryItem] {
        guard let app else { return [] }
        var out: [URLQueryItem] = []
        if let v = appValue(app.version) { out.append(URLQueryItem(name: "app_version", value: v.replacingOccurrences(of: "+", with: "%2B"))) }
        if let b = appValue(app.build) { out.append(URLQueryItem(name: "app_build", value: b.replacingOccurrences(of: "+", with: "%2B"))) }
        return out
    }

    /// `key`: the key the Client asks under (`KeyBuilds.tag`), nil for a store of no key; `tokenKey`: the key the stored
    /// app token names, read before the Client asks a token of its own.
    init(storage: URL, trustedKeys: [Data], app: AppIdentity? = nil, key: String? = nil, tokenKey: String? = nil) {
        appParameters = Self.appParameters(app)
        file = JSONFile(url: storage.appendingPathComponent("cloud/config.json"))
        bucketFile = storage.appendingPathComponent("cloud/rollout-bucket")
        verifier = ConfigVerifier(trustedKeys: trustedKeys)
        self.key = key
        // unreadable is taken as not there here, because the config is fetched again; until it is, none is in
        // force, and without one sharing is not offered and nothing is uploaded
        var saved = file.read().takingUnreadableAsMissing
        let owner = KeyBuilds.owner(keyID: key, storedKey: saved?.key, tokenKey: tokenKey)
        stateOwner = owner
        // SDK 4.1.1: a config an earlier SDK stored with no key is written again with the key that owns
        // it, so its owner stays as found now (the stored token changes once this Client asks its own)
        if key != nil, var s = saved, s.key == nil {
            s.key = owner
            file.write(s)
            saved = s
        }
        // another key's stored config is never this Client's config in force, not even offline
        if let s = saved, owns(s), let c = try? verifier.verify(body: s.body, signature: s.signature, keyID: s.keyID) {
            state.withLock { $0 = c }
            SDKLatest.note(body: s.body)
        }
    }

    /// SDK 4.1.1: whether a stored config is this Client's: asked under its key (one stored with no
    /// key: owned by `stateOwner`). A store of no key owns whatever is stored.
    private func owns(_ s: Saved) -> Bool {
        guard let key else { return true }
        return (s.key ?? stateOwner) == key
    }

    /// The stored config when it is this Client's (`owns`); another key's is never read, for an If-None-Match or anything.
    private func ownSaved() -> Saved? {
        // unreadable is taken as not there here, as at each caller before 4.1.1
        guard let s = file.read().takingUnreadableAsMissing, owns(s) else { return nil }
        return s
    }

    /// The current verified config, nil when there is none or it expired.
    var current: RemoteConfig? {
        state.withLock { c in
            if let x = c, x.expiresAt <= Date() { c = nil }
            return c
        }
    }

    /// For `diagnose()`: `fresh` when a verified config that has not expired is in force, `stale` when the stored one is
    /// past its `expires_at`, `none` when there is none.
    var status: String {
        if current != nil { return "fresh" }
        // unreadable is taken as not there here: this is a word for the diagnosis
        return ownSaved() != nil ? "stale" : "none"
    }

    /// Whether Quran Lab answered this install's key: a config was fetched or confirmed in this process, or a verified
    /// one is in force.
    var answered: Bool { lastFetch.withLock { $0 } != nil || current != nil }

    /// The version of the newest SDK release the config in force names (`sdk_latest`), when it names one.
    var latest: String? {
        // unreadable is taken as not there here: the note of a newer SDK is a line for the developer
        guard current != nil, let n = ownSaved().flatMap({ SDKLatest.parse($0.body) }),
              ModelVersion.isVersion(n.version) else { return nil }
        return n.version
    }

    /// SDK 4.0.5 (SPLIT_40 35.8): the identity of the config in force, which a stored P is kept with: its ETag, or the
    /// SHA-256 of its signed body when it came without one; nil when none is in force.
    var identity: String? {
        // unreadable is taken as not there here: a P stored with it is then not read back, and P starts at the first host
        guard current != nil, let s = ownSaved() else { return nil }
        if let e = s.etag, !e.isEmpty { return e }
        return SHA256.hash(data: s.body).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// The staged-rollout bucket: one number 0 to 99, drawn once and kept on the device. One of
    /// 100 values identifies no one.
    var bucket: Int {
        // unreadable is taken as not there here, because a new bucket is drawn (one number of 100)
        if let s = try? String(contentsOf: bucketFile, encoding: .utf8),
           let b = Int(s.trimmingCharacters(in: .whitespacesAndNewlines)), (0..<100).contains(b) {
            return b
        }
        let b = Int.random(in: 0..<100)
        try? FileManager.default.createDirectory(at: bucketFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data(String(b).utf8).write(to: bucketFile, options: StorageProtection.atomic)
        return b
    }

    /// GET /v1/config with `If-None-Match` (a 304 keeps the stored signed body), except within an hour of the stored
    /// body's expiry, when a freshly signed body is asked for.
    func fetch(http: HTTPClient, apiURL: URL, token: String, now: Date = Date()) async throws(CloudError) -> RemoteConfig {
        var c = URLComponents(url: apiURL.appendingPathComponent("v1/config"), resolvingAgainstBaseURL: false)!
        c.queryItems = [URLQueryItem(name: "bucket", value: String(bucket)), URLQueryItem(name: "sdk", value: SDKInfo.version)]
        let pin = pinned.withLock { $0 }
        if let pin { c.queryItems?.append(URLQueryItem(name: "model_version", value: pin)) }
        // section 27 (4.0.1): the app's version and build after the parameters of before, already percent-encoded
        if !appParameters.isEmpty { c.percentEncodedQueryItems = (c.percentEncodedQueryItems ?? []) + appParameters }
        var r = URLRequest(url: c.url!)
        r.setValue("Bearer \(token)", forHTTPHeaderField: "authorization")
        // unreadable is taken as not there here, because the config is then asked for in full; SDK 4.1.1 (50.2 item 2): so is
        // another key's stored config, whose ETag is never sent
        let saved = ownSaved()
        let stored = current
        let conditional: Bool
        if let etag = saved?.etag, saved?.pin == pin, let stored, stored.expiresAt.timeIntervalSince(now) > 3600 {
            r.setValue(etag, forHTTPHeaderField: "if-none-match")
            conditional = true
        } else {
            conditional = false
        }
        // 28.3: the answer this route asks for is a config that verifies, or a 304 to a request with If-None-Match; any
        // other 2xx is unreachable on that host, and the next host is asked
        let verifier = self.verifier
        let resp = try await http.send(r, accepting: { (a: HTTPClient.Response) -> Bool in
            if a.status == 304 { return conditional }
            return (try? verifier.verify(body: a.body, signature: a.header("x-qlab-signature"), keyID: a.header("x-qlab-key-id"), now: now)) != nil
        })
        if resp.status == 304, let stored {
            lastFetch.withLock { $0 = now }
            return stored
        }
        guard (200..<300).contains(resp.status) else {
            if resp.status >= 500 { throw .offline("HTTP \(resp.status)") }
            let o = (try? JSONSerialization.jsonObject(with: resp.body)) as? [String: Any]
            throw .rejected(status: resp.status, code: o?["error"] as? String ?? "http_\(resp.status)", message: HTTPClient.message(o),
                            reason: HTTPClient.reason(o))
        }
        let sig = resp.header("x-qlab-signature"), kid = resp.header("x-qlab-key-id")
        let cfg = try verifier.verify(body: resp.body, signature: sig, keyID: kid, now: now)
        SDKLatest.note(body: resp.body)
        file.write(Saved(body: resp.body, signature: sig ?? "", keyID: kid, etag: resp.header("etag"), pin: pin, key: key))
        state.withLock { $0 = cfg }
        lastFetch.withLock { $0 = now }
        return cfg
    }
}
