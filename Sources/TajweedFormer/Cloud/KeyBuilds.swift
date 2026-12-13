import CryptoKit
import Foundation

/// SDK 4.1.1: a key's own builds. A storage folder may serve more than one
/// developer key: an app's debug build with its development key and its release build with its production key are the
/// same app on the same device, with the same storage folder. What a Client keeps from its key's answers is that key's:
/// the app token (50.2 item 1), the stored signed config with its etag, expiry and pin, and a remembered refusal (item 2),
/// and the current-build record of each model (item 3, `ModelStore.key`). The build folders, their install records, the
/// device forms and the kept leases stay shared per build (item 4). The vectors are `key_builds_50.json`
/// (KeyBuilds50VectorTests).
///
/// The report it comes from (2026-12-12): an app with its production key (stable, 4.0.0) and its development key (beta,
/// 4.1.3) on one device. Its release build opened 4.1.3, a build only the development key's config named: the stored
/// config and the build in use were kept per storage folder, and the open took the build in use whatever key named it.
enum KeyBuilds {
    /// 50.1: the id of a developer key `qlk_v1_<id>_<signature>`: one of 3 to 40 lower-case letters, digits and `-`, not
    /// starting or ending with `-`, then `_` and 22 base64url characters. Nil for a string not of that form.
    static func keyID(_ key: String?) -> String? {
        guard let key, key.hasPrefix("qlk_v1_") else { return nil }
        let rest = Array(key.utf8.dropFirst("qlk_v1_".count))
        guard rest.count >= 3 + 1 + 22 else { return nil }
        let signature = rest.suffix(22), id = rest.dropLast(23)
        guard rest[rest.count - 23] == UInt8(ascii: "_"), signature.allSatisfy(isBase64URL), (3...40).contains(id.count),
              id.allSatisfy({ isLowerAlnum($0) || $0 == UInt8(ascii: "-") }),
              let first = id.first, let last = id.last, isLowerAlnum(first), isLowerAlnum(last) else { return nil }
        return String(decoding: id, as: UTF8.self)
    }

    /// The key this Client's stored state is kept with: its key id, or for a string that has none (no such key reaches
    /// the server) a stable function of it that is never a key id.
    static func tag(_ key: String) -> String {
        keyID(key) ?? "~" + Data(SHA256.hash(data: Data(key.utf8)).prefix(8)).hex
    }

    /// 50.1: the key a stored app token names, the `k` claim of its payload (`qlt_v1.` or `qlt_v2.`, base64url of a JSON
    /// object, `.`, the signature). Nil for a token whose payload cannot be read, or that names no `k`.
    static func tokenKey(_ token: String) -> String? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "qlt_v1" || parts[0] == "qlt_v2", (16...640).contains(parts[1].utf8.count),
              parts[1].utf8.allSatisfy(isBase64URL), !parts[2].isEmpty, parts[2].utf8.allSatisfy(isBase64URL),
              let payload = Data(base64URL: String(parts[1])),
              let claims = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any],
              let k = claims["k"] as? String, !k.isEmpty else { return nil }
        return k
    }

    /// 50.2 item 1: whether a stored token may be sent by the Client of `keyID`: never one that names another key; one
    /// that names no key is kept, as before.
    static func tokenUse(keyID: String?, token: String) -> Bool {
        guard let k = tokenKey(token) else { return true }
        return k == keyID
    }

    /// 50.2 item 2: whose stored state is: the key it was written with, else (written before 4.1.1) the key the stored
    /// token names, else the Client's own.
    static func owner(keyID: String?, storedKey: String?, tokenKey: String?) -> String? {
        storedKey ?? tokenKey ?? keyID
    }

    /// The key the app token stored in `storage` names (`cloud/token.json`), read before this Client asks a token of its
    /// own: the key that owns the state an SDK before 4.1.1 wrote with no key.
    static func storedTokenKey(storage: URL) -> String? {
        struct Stored: Codable { let token: String }
        // unreadable is taken as not there here: the state written before 4.1.1 is then the Client's own (50.2 item 2)
        return JSONFile<Stored>(url: storage.appendingPathComponent("cloud/token.json")).read().takingUnreadableAsMissing
            .flatMap { tokenKey($0.token) }
    }

    /// 50.2 item 3, in the vectors' words: what the app's open does with this key's build in use and the build its
    /// config in force names, as `TajweedClient.install` does it: the build in use (`in_use`, or `in_use_update` while
    /// the config names another, which downloads and trials, 44.2), else a first install of the config's build
    /// (`first_install`), else `needs_connection`.
    static func open(inUse: String?, config: String?) -> String {
        if let inUse { return config == nil || config == inUse ? "in_use" : "in_use_update" }
        return config != nil ? "first_install" : "needs_connection"
    }

    /// 50.2 item 5: whether an install certificate is this key's (its `key` line is this key's id): one of another key
    /// is not used, and the Client attests before its first lease. A certificate that names no key is kept.
    static func isOwnCertificate(_ certificateKey: String, key: String) -> Bool {
        certificateKey.isEmpty || certificateKey == (keyID(key) ?? TokenProvider.keyID(key))
    }

    private static func isLowerAlnum(_ c: UInt8) -> Bool {
        (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(c) || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(c)
    }

    private static func isBase64URL(_ c: UInt8) -> Bool {
        isLowerAlnum(c) || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(c) || c == UInt8(ascii: "-") || c == UInt8(ascii: "_")
    }
}
