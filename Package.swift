// swift-tools-version:6.0
import PackageDescription

// TajweedFormer SDK 4.0.0: TajweedFormer on iPhone and Mac, on Quran Lab's closed Core. The model is encrypted end
// to end: the SDK downloads ciphertext, the Core installs it to this device's form and opens it from a lease, and no
// plaintext model file is ever written. The SDK holds the public parts: the API, audio, networking, the install's
// key store, the consent sheet and sharing.
let package = Package(
    name: "TajweedFormer",
    platforms: [.iOS(.v15), .macOS(.v12)],
    products: [
        .library(name: "TajweedFormer", targets: ["TajweedFormer"]),
    ],
    targets: [
        // The Core (quranlab-core), a dynamic framework per slice (ios-arm64, ios-arm64-simulator, macos-arm64) that
        // exports only the functions of qlcore.h. Published with each release;
        // SwiftPM checks it against the checksum below.
        .binaryTarget(name: "QuranLabCore", url: "https://cdn.quranlab.ai/sdk/apple/4.1.0/QuranLabCore.xcframework.zip", checksum: "01fd71c16737fe38da3714c487539af07cb784f885014d2c5eee2106e5f067e3"),
        // libopus 1.6.1 for sharing, compiled from its source like any other target (scripts/opus/vendor_opus.sh).
        .target(
            name: "COpus",
            exclude: ["COPYING"],
            cSettings: [
                .define("HAVE_CONFIG_H"), .define("OPUS_BUILD"),
                .headerSearchPath("."), .headerSearchPath("include/COpus"), .headerSearchPath("celt"),
                .headerSearchPath("silk"), .headerSearchPath("silk/float"), .headerSearchPath("silk/fixed"),
            ]
        ),
        // SDK 4.1.0: the open reader of the reference data's pack (tajweedformer-sdk 8815042's
        // tajweed/src/reference.c and zf_tajweed.h, API version 5, byte copies: SOURCE.txt), in the SDK's own code
        // the reader's functions renamed (include/CTajweedReference.h: contract 43.10), so an app linking the open reader too
        // links
        .target(name: "CTajweedReference", exclude: ["SOURCE.txt"],
                cSettings: [
                    .define("zf_tajweed_reference_open", to: "tfa_reference_open"),
                    .define("zf_tajweed_reference_open_memory", to: "tfa_reference_open_memory"),
                    .define("zf_tajweed_reference_close", to: "tfa_reference_close"),
                    .define("zf_tajweed_reference_ayah_count", to: "tfa_reference_ayah_count"),
                    .define("zf_tajweed_reference_units", to: "tfa_reference_units"),
                    .define("zf_tajweed_reference_tokens_sha256", to: "tfa_reference_tokens_sha256"),
                    .define("zf_tajweed_reference_open_with", to: "tfa_reference_open_with"),
                    .define("zf_tajweed_reference_open_memory_with", to: "tfa_reference_open_memory_with"),
                    .define("zf_tajweed_reference_build_begin", to: "tfa_reference_build_begin"),
                    .define("zf_tajweed_reference_build_put", to: "tfa_reference_build_put"),
                    .define("zf_tajweed_reference_build_end", to: "tfa_reference_build_end"),
                    .define("zf_tajweed_reference_build_abort", to: "tfa_reference_build_abort"),
                    .define("zf_tajweed_reference_has_all", to: "tfa_reference_has_all"),
                    .define("zf_tajweed_reference_unit_flags", to: "tfa_reference_unit_flags"),
                    .define("zf_tajweed_reference_madd", to: "tfa_reference_madd"),
                    .define("zf_tajweed_reference_word_forms", to: "tfa_reference_word_forms"),
                    .define("zf_tajweed_reference_form", to: "tfa_reference_form"),
                    .define("zf_tajweed_reference_cross_ayah", to: "tfa_reference_cross_ayah"),
                    .define("zf_tajweed_reference_name_count", to: "tfa_reference_name_count"),
                    .define("zf_tajweed_reference_name", to: "tfa_reference_name"),
                    .define("zf_tajweed_reference_ayah_json", to: "tfa_reference_ayah_json"),
                ]),
        .target(
            name: "TajweedFormer",
            dependencies: ["QuranLabCore", "COpus", "CTajweedReference"],
            resources: [.copy("Resources/SelfTest"), .copy("Resources/SharingCopy"), .copy("Resources/Errors"),
                        .copy("Resources/Vocabulary"), .copy("Resources/PrivacyInfo.xcprivacy")]
        ),
        .testTarget(name: "TajweedFormerTests", dependencies: ["TajweedFormer", "COpus", "CTajweedReference"],
                    resources: [.copy("Fixtures")]),
    ],
    swiftLanguageModes: [.v6]
)
