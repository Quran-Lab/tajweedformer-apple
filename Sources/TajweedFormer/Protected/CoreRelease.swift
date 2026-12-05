import Foundation

/// The Core release this SDK is pinned to: Core 4.1.0-c4 (quranlab-core c8377a2, release-4.1.0; contract release-4.1.0
/// bee56c8, 1.23.6), as Android's and C's `CORE_RELEASE`. The binaries are not in this repository:
/// `scripts/build_core_xcframework.py --from-release <the release's folder>` wraps the release's shipped dylibs into
/// QuranLabCore.xcframework (the install name becomes the framework's, the integrity regions stay as they are), and
/// `CoreReleasePinTests` checks a build linked against it (the production pins). The unit tests link the test release
/// 4.0.0-c1 built from the same source instead (`--test-release`, the contract's test root).
/// SDK 4.1.0: from 4.0.0-c3. c4 exports spec fix 17's `qlc_lease_time` and `qlc_clock_ask`, so
/// the signed time of every lease answer reaches the Core before its accept.
enum CoreRelease {
    static let release = "4.1.0-c4"
    static let core = "quranlab-core c8377a2"
    /// The SwiftPM checksum (SHA-256) of QuranLabCore.xcframework.zip as `--from-release` and `ditto -c -k
    /// --sequesterRsrc --keepParent` made it, the release tools' `--core-checksum`.
    /// 4.0.2 to 4.0.5 shipped c3's, c0ff71dbd6c2c99308507da1827c02d0735e9d7b21faa7610cd35abab80a0706.
    static let xcframeworkZip = "01fd71c16737fe38da3714c487539af07cb784f885014d2c5eee2106e5f067e3"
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

    /// The xcframework's slices (the Core's macos-x86_64, digest a8ce4e12f9f452b346c661eb214fad715002ebf588c6a0435cfcf6d7ca6d810b,
    /// shipped 7409dae1b2ae974bf98ebd8172126a2d4a211df140f6bc348648e772ac1982cb, is not in it: the SDK is for Apple
    /// silicon Macs).
    static let slices: [String: Slice] = [
        "ios-arm64": Slice(digest: "ab7109b7d6a5d7f83c8e8bb638216d767e9743ca843ffe308b608432a62c4613",
                           shipped: "edb546e80a1b31e232283b8eec5a7733e4238932ed75d674b741580036412aae",
                           framework: "74238614ecc25331bf2401ab50a0b1b64e4d292806fe3e901e3a0d3de6d117a0"),
        "ios-arm64-simulator": Slice(digest: "f5bc8336aa21f3eb91c603e8e9263fd44e0d10a1961384fb86e9d4ea2d48d444",
                                     shipped: "c5e001108b283f7cb0f7d9e2bb4c681782f4ea805fb4cff3f809aec609bbaf82",
                                     framework: "4e76002219ec5402592edebc8d1d26d0d09b52dec72dddcc68f83235b9d22571"),
        "macos-arm64": Slice(digest: "977d3c766fd76ec1b563630a333cd9b995c55bf19ac55a569d9f61d614b67031",
                             shipped: "926f0dc8ccc47db986211dd3a0b5bb397beffc14a87d203c6b40103fb356f05b",
                             framework: "4ff65c7d3582112933581a2390e20ee8e96fac9105f311b0929bc06cb7d2a5df"),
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
    /// the clock record for a route other than the lease's. In the pinned 4.1.0-c4 (not in 4.0.0-c3). The SDK finds
    /// `qlc_lease_time` by name at run time (`CoreOptional.leaseTime`) and calls nothing with a Core without them.
    static let clockAnchorFunctions = ["qlc_clock_ask", "qlc_lease_time"]
}
