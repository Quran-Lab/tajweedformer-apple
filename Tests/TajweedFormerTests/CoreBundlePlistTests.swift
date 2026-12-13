import CryptoKit
import Foundation
import XCTest
@testable import TajweedFormer

/// SDK 4.0.2: App Store Connect refuses an app whose embedded framework has a `CFBundleVersion` that is not up to three
/// period-separated non-negative integers. The Core framework of 4.0.0 and 4.0.1 had "4.0.0-c3", so no app with the SDK
/// could be uploaded. Each slice of the release Core's xcframework at the package root now has the build number, the
/// release in `QLCoreRelease`, and the rest of a framework's Info.plist as App Store Connect reads it. Runs where the
/// package root holds the release Core (the c3 tier); the public package fetches the zip instead, and the test release
/// (4.0.0-c1) is not the release Core.
final class CoreBundlePlistTests: XCTestCase {
    static let plists = [
        ("ios-arm64", "ios-arm64/QuranLabCore.framework/Info.plist", "iPhoneOS", "MinimumOSVersion"),
        ("ios-arm64-simulator", "ios-arm64-simulator/QuranLabCore.framework/Info.plist", "iPhoneSimulator",
         "MinimumOSVersion"),
        ("macos-arm64", "macos-arm64/QuranLabCore.framework/Versions/A/Resources/Info.plist", "MacOSX",
         "LSMinimumSystemVersion"),
    ]

    func testTheCoreFrameworksInfoPlistIsOneAppStoreConnectTakes() throws {
        guard CoreHost.version.hasPrefix(CoreRelease.release + " ") else {
            throw XCTSkip("the linked Core is \(CoreHost.version), not the release \(CoreRelease.release)")
        }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let xcf = root.appendingPathComponent("QuranLabCore.xcframework")
        guard FileManager.default.fileExists(atPath: xcf.path) else {
            throw XCTSkip("no QuranLabCore.xcframework at the package root (the public package fetches the zip)")
        }
        for (slice, path, platform, minKey) in Self.plists {
            let d = try XCTUnwrap(NSDictionary(contentsOf: xcf.appendingPathComponent(path)) as? [String: Any], path)
            let v = try XCTUnwrap(d["CFBundleVersion"] as? String, "\(slice): CFBundleVersion")
            XCTAssertNotNil(v.range(of: #"^[0-9]+(\.[0-9]+){0,2}$"#, options: .regularExpression),
                            "\(slice): CFBundleVersion \(v) is not up to three period-separated integers")
            XCTAssertEqual(v, CoreRelease.bundleVersion, slice)
            XCTAssertEqual(d["QLCoreRelease"] as? String, CoreRelease.release, slice)
            XCTAssertEqual(d["CFBundleShortVersionString"] as? String, "4.0.0", slice)
            XCTAssertEqual(d["CFBundleIdentifier"] as? String, "ai.quranlab.core", slice)
            XCTAssertEqual(d["CFBundlePackageType"] as? String, "FMWK", slice)
            XCTAssertEqual(d["CFBundleExecutable"] as? String, "QuranLabCore", slice)
            XCTAssertEqual(d["CFBundleSupportedPlatforms"] as? [String], [platform], slice)
            XCTAssertNotNil(d[minKey] as? String, "\(slice): \(minKey)")
        }
    }

    /// SDK 4.1.1: the Core's zip as a release publishes it (`build_core_xcframework.py --zip`) holds the xcframework's
    /// own files and nothing beside them. Up to 4.1.0 it was made with `ditto -c -k --sequesterRsrc`, which added a
    /// `__MACOSX` folder of AppleDouble files (`._<name>`). Runs where the package root holds the zip next to the
    /// release Core.
    func testTheCoreZipHoldsOnlyTheFrameworksFiles() throws {
        guard CoreHost.version.hasPrefix(CoreRelease.release + " ") else {
            throw XCTSkip("the linked Core is \(CoreHost.version), not the release \(CoreRelease.release)")
        }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let zip = root.appendingPathComponent("QuranLabCore.xcframework.zip")
        guard FileManager.default.fileExists(atPath: zip.path) else {
            throw XCTSkip("no QuranLabCore.xcframework.zip at the package root (build_core_xcframework.py --zip)")
        }
        let bytes = try Data(contentsOf: zip)
        let names = try XCTUnwrap(Self.zipEntryNames(bytes), "the zip's central directory does not read")
        XCTAssertFalse(names.isEmpty)
        for n in names {
            XCTAssertTrue(n.hasPrefix("QuranLabCore.xcframework/"), n)
            let parts = n.split(separator: "/")
            XCTAssertFalse(parts.contains { $0 == "__MACOSX" || $0 == ".DS_Store" || $0.hasPrefix("._") }, n)
        }
        for slice in ["ios-arm64", "ios-arm64-simulator", "macos-arm64"] {
            XCTAssertTrue(names.contains("QuranLabCore.xcframework/\(slice)/QuranLabCore.framework/QuranLabCore"), slice)
        }
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(digest, CoreRelease.xcframeworkZip, "the zip is not the one CoreRelease names")
    }

    /// The names in a zip's central directory, or nil when it does not read (no end record, an entry out of bounds).
    static func zipEntryNames(_ d: Data) -> [String]? {
        let b = [UInt8](d)
        func u16(_ i: Int) -> Int { Int(b[i]) | Int(b[i + 1]) << 8 }
        func u32(_ i: Int) -> Int { u16(i) | u16(i + 2) << 16 }
        guard b.count >= 22 else { return nil }
        // the end of central directory record: the last one, its comment at most 65535 bytes
        var end = b.count - 22
        while end >= max(0, b.count - 22 - 65535), u32(end) != 0x0605_4b50 { end -= 1 }
        guard end >= 0, u32(end) == 0x0605_4b50 else { return nil }
        let count = u16(end + 10)
        var at = u32(end + 16)
        var names: [String] = []
        for _ in 0..<count {
            guard at + 46 <= b.count, u32(at) == 0x0201_4b50 else { return nil }
            let (n, extra, comment) = (u16(at + 28), u16(at + 30), u16(at + 32))
            guard at + 46 + n <= b.count, let name = String(bytes: b[(at + 46)..<(at + 46 + n)], encoding: .utf8) else { return nil }
            names.append(name)
            at += 46 + n + extra + comment
        }
        return names
    }
}
