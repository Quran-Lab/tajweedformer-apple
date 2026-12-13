import Foundation

/// The Core release this SDK is pinned to: Core 4.1.1-c4 (quranlab-core f5f0ee6, release-4.1.1-c4: 4.1.0-c4 with the
/// engine's thread pool fix, a step of a chunk no longer waits for the slowest thread to get a core; contract
/// release-4.1.0 bee56c8, 1.23.6), as Android's `CORE_RELEASE` since 4.1.2. The binaries are not in this repository:
/// `scripts/build_core_xcframework.py --from-release <the release's folder>` wraps the release's shipped dylibs into
/// QuranLabCore.xcframework (the install name becomes the framework's, the integrity regions stay as they are), and
/// `CoreReleasePinTests` checks a build linked against it (the production pins). The unit tests link the test release
/// 4.0.0-c1 built from the same source instead (`--test-release`, the contract's test root).
/// SDK 4.1.0: from 4.0.0-c3. c4 exports spec fix 17's `qlc_lease_time` and `qlc_clock_ask`, so
/// the signed time of every lease answer reaches the Core before its accept.
/// SDK 4.1.1: from 4.1.0-c4 (the same functions; qlcore.h and the integrity regions' reader are unchanged).
enum CoreRelease {
    static let release = "4.1.1-c4"
    static let core = "quranlab-core f5f0ee6"
    /// The SwiftPM checksum (SHA-256) of QuranLabCore.xcframework.zip as `build_core_xcframework.py --zip` makes it from
    /// the `--from-release` xcframework, the release tools' `--core-checksum`. SDK 4.1.1: the zip holds only the
    /// xcframework's files and is the same bytes every time it is made from them (`--repack <it> --zip` gives it too).
    /// 4.1.0 shipped 4.1.0-c4 zipped with `ditto -c -k --sequesterRsrc --keepParent`, with a __MACOSX folder beside it,
    /// 01fd71c16737fe38da3714c487539af07cb784f885014d2c5eee2106e5f067e3 (zipped by --zip it is
    /// bfe83f644eb01d8328c55383844e4b0b3c71d83ec373847f55c51547497c3f0a); 4.0.2 to 4.0.5 shipped c3's,
    /// c0ff71dbd6c2c99308507da1827c02d0735e9d7b21faa7610cd35abab80a0706.
    static let xcframeworkZip = "0cf2e2dc9aad7002e3e0565ea3fa81ecbd3b8881990f1a3f9c3f34a62f63dce0"
    /// The build number in the Core framework's `CFBundleVersion` (`--repack`'s `bundle_version`: the n of "-cn").
    static let bundleVersion = "4"

    struct Slice: Sendable, Equatable {
        /// The integrity digest in the server's `core_releases` row for this target.
        let digest: String
        /// SHA-256 of the release's shipped `qlcore.dylib`.
        let shipped: String
        /// SHA-256 of the framework binary `--from-release` makes from it (the same code; install name and ad hoc
        /// signature only).
        let framework: String
    }

    /// The xcframework's slices (the Core's macos-x86_64, digest ed1af4d84e82d81c2295bcb47775e0bcb954120ae3f78e836f75f953397f6fcb,
    /// shipped c30fc1ac19b70f160d83dfa62b3a859f3d836ce07668055c86012bf74f8d09e1, is not in it: the SDK is for Apple
    /// silicon Macs).
    static let slices: [String: Slice] = [
        "ios-arm64": Slice(digest: "bf0acbff60d84003caa0b84407ccc70af5a96dc3539715a0a597402bc63110a9",
                           shipped: "a4ded1c17a1e20209a7da3f69e762e8cfd99604b6bccc194d0493ecbe0037a85",
                           framework: "e3f7aa1a3626260b1b89707fbd58d6118b9ad1ae8c6d600868123fbbd9debcc9"),
        "ios-arm64-simulator": Slice(digest: "97ceec6a58693d1ff3a31b1afbe668e65aab9714192c5c160a92a3b273a6fa42",
                                     shipped: "38bbbe76e389ec851e7b7281bc2b9cb53087f4c81d5d60965438c5774c3a484b",
                                     framework: "31fa98f0ae01a2fa96dc412629a960b510d81609451be4ccb330f0b8914228bc"),
        "macos-arm64": Slice(digest: "24b723578de11c42b0789e990db23930cbe41a9b05dc2fc6a09a59d407b7b510",
                             shipped: "7e61c525c0f22a7cf033c89b11ce9a3eb085d28d64d2937c65829ac09bd4ea98",
                             framework: "ec898894caf96cab8eb664e74eff34e2cb95d86b3ac3f20ff48adafe4320e01e"),
    ]

    /// Every function of qlcore.h the SDK knows (65), each exported by the pinned c4: c3's 63 (the grace's
    /// `qlc_lease_attempt` and `qlc_lease_grace` among them) and the two of spec fix 17 (`clockAnchorFunctions`).
    static let functions = [
        "qlc_accel_allowed", "qlc_accel_prepare", "qlc_accel_release", "qlc_attest_sig", "qlc_calibration",
        "qlc_clock_ask", "qlc_create",
        "qlc_days_judged", "qlc_days_mark", "qlc_days_read", "qlc_days_seal", "qlc_days_trend_sent", "qlc_destroy",
        "qlc_detail", "qlc_install", "qlc_lease_accept", "qlc_lease_ask", "qlc_lease_attempt", "qlc_lease_eph",
        "qlc_lease_grace", "qlc_lease_piece", "qlc_lease_time", "qlc_model_chunk_ms", "qlc_model_close", "qlc_model_open",
        "qlc_model_token_count", "qlc_model_token_name", "qlc_notice", "qlc_open_default_options", "qlc_recited_begin",
        "qlc_recited_done", "qlc_recited_feed", "qlc_recited_feed_stream", "qlc_recited_finish", "qlc_recited_index",
        "qlc_recited_open", "qlc_recited_reported", "qlc_recited_totals", "qlc_reference_ayah_count",
        "qlc_reference_expected", "qlc_refusal_accept", "qlc_resampler_create", "qlc_resampler_destroy",
        "qlc_resampler_finish", "qlc_resampler_max_out", "qlc_resampler_push", "qlc_resampler_reset", "qlc_set_site",
        "qlc_stream_backend", "qlc_stream_create", "qlc_stream_create_on", "qlc_stream_destroy", "qlc_stream_finish",
        "qlc_stream_greedy", "qlc_stream_heads", "qlc_stream_push", "qlc_stream_push_s16", "qlc_stream_reset",
        "qlc_stream_set_callback", "qlc_stream_set_heads", "qlc_stream_topk", "qlc_tick", "qlc_topk", "qlc_usage",
        "qlc_version",
    ]

    /// The exports of spec fix 17 (`QLC_CLOCK_ANCHOR`): the lease answer's signed time and
    /// the clock record for a route other than the lease's. In the pinned 4.1.1-c4, as in 4.1.0-c4 (not in 4.0.0-c3). The SDK finds
    /// `qlc_lease_time` by name at run time (`CoreOptional.leaseTime`) and calls nothing with a Core without them.
    static let clockAnchorFunctions = ["qlc_clock_ask", "qlc_lease_time"]
}
