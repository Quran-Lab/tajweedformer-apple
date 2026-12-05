import Foundation
import XCTest
@testable import TajweedFormer

/// Where a build's files may come from (`ProtectedRuntime.acceptedBase`): https and Quran Lab's own hosts only, as the
/// C SDK's `base_ok`. The staging hook (`StagingHooks.baseHosts`) exists in debug builds only: run with
/// `swift test -c release --filter AcceptedBaseTests`, a release build has no hook and refuses the staging host.
final class AcceptedBaseTests: XCTestCase {
    static let staging = URL(string: "https://cdn-staging.example.com/models/Quran-Lab/m/b/sdk/v4.0/")!

    func testOnlyQuranLabHostsOverHttps() {
        for ok in ["https://cdn.quranlab.ai/models/Quran-Lab/m/b/sdk/v4.0/", "https://quranlab.ai/m/", "https://eu.cdn.quranlab.ai/x/"] {
            XCTAssertNotNil(ProtectedRuntime.acceptedBase(URL(string: ok)), ok)
        }
        for bad in ["http://cdn.quranlab.ai/m/", "https://cdn.quranlab.ai.evil.example/m/", "https://evilquranlab.ai/m/",
                    "https://cdn.quranlab.ai:8443/m/", "https://cdn.quranlab.ai/m", "https://cdn.quranlab.ai/a/../b/",
                    "https://user@cdn.quranlab.ai/m/", "https://cdn.quranlab.ai/m/?x=1", Self.staging.absoluteString] {
            XCTAssertNil(ProtectedRuntime.acceptedBase(URL(string: bad)), bad)
        }
    }

    /// Debug builds only: the hook takes a named staging host over https, and nothing else; without it the host is
    /// refused again.
    func testTheStagingHookIsDebugOnly() {
        #if DEBUG
        StagingHooks.baseHosts.withLock { $0 = ["cdn-staging.example.com"] }
        defer { StagingHooks.baseHosts.withLock { $0 = [] } }
        XCTAssertNotNil(ProtectedRuntime.acceptedBase(Self.staging))
        XCTAssertNil(ProtectedRuntime.acceptedBase(URL(string: "http://cdn-staging.example.com/m/")), "https only")
        XCTAssertNil(ProtectedRuntime.acceptedBase(URL(string: "https://other.workers.dev/m/")), "the named host only")
        StagingHooks.baseHosts.withLock { $0 = [] }
        XCTAssertNil(ProtectedRuntime.acceptedBase(Self.staging))
        #else
        XCTAssertNil(ProtectedRuntime.acceptedBase(Self.staging), "a release build has no hook")
        #endif
    }

    /// A compiled accelerator program that a process left in the dispatch folder (it ended during a prepare) is gone at
    /// the next start: the protected runtime empties the folder when it is made (seen on an iPhone).
    func testADispatchFolderLeftByAProcessIsEmptiedAtTheStart() throws {
        let storage = Fixtures.storage()
        let left = storage.appendingPathComponent("core/dispatch/0123456789abcdef.mlmodelc/weights")
        try FileManager.default.createDirectory(at: left, withIntermediateDirectories: true)
        try Data("plaintext program".utf8).write(to: left.appendingPathComponent("weight.bin"))
        try Data("program".utf8).write(to: left.deletingLastPathComponent().appendingPathComponent("model.mil"))
        _ = ProtectedRuntime(storage: storage, server: nil, keys: InstallKeyring(storage: storage))
        let inside = try FileManager.default.contentsOfDirectory(atPath: storage.appendingPathComponent("core/dispatch").path)
        XCTAssertEqual(inside, [], "nothing a prepare wrote survives the start")
    }

    /// SDK 4.0.5: each prepare has a dispatch folder of its own, and neither a start (a second Client made) nor another
    /// prepare empties the folder of a prepare in flight in this process; its own end does. Until 4.0.4 both emptied the
    /// one folder under a package Core ML was loading.
    func testAPrepareInFlightKeepsItsDispatchFolder() throws {
        let storage = Fixtures.storage()
        let first = AcceleratorGate.dispatchFolder(storage: storage)
        let pkg = first.appendingPathComponent("0123456789abcdef.mlmodelc/weights")
        try FileManager.default.createDirectory(at: pkg, withIntermediateDirectories: true)
        try Data("program".utf8).write(to: pkg.appendingPathComponent("weight.bin"))
        // a second Client made, and a second prepare begun, while the first loads its package
        _ = ProtectedRuntime(storage: storage, server: nil, keys: InstallKeyring(storage: storage))
        let second = AcceleratorGate.dispatchFolder(storage: storage)
        XCTAssertNotEqual(first, second)
        XCTAssertTrue(FileManager.default.fileExists(atPath: pkg.appendingPathComponent("weight.bin").path),
                      "the first prepare's package is still there")
        AcceleratorGate.release(first)
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path), "its own end removes it")
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
        AcceleratorGate.release(second)
        // a folder no prepare of this process holds (one a process left) goes at the next start
        let left = storage.appendingPathComponent("core/dispatch").appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("x.mlmodelc")
        try FileManager.default.createDirectory(at: left, withIntermediateDirectories: true)
        _ = ProtectedRuntime(storage: storage, server: nil, keys: InstallKeyring(storage: storage))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: storage.appendingPathComponent("core/dispatch").path), [])
    }

    /// SDK 4.1.0: the dispatch folder is made with the class the Core now writes the compiled package with,
    /// `completeUntilFirstUserAuthentication`, on iOS, and with none on macOS (which refuses a class on an ordinary
    /// volume); until 4.0.5 both asked `complete`. The folder is there on either.
    func testTheDispatchFolderHasTheClassOfTheCompiledPackage() throws {
        let attributes = AcceleratorGate.dispatchAttributes
        #if os(iOS)
        XCTAssertEqual(attributes[.protectionKey] as? FileProtectionType, .completeUntilFirstUserAuthentication)
        #else
        XCTAssertTrue(attributes.isEmpty, "macOS: no protection class asked")
        #endif
        XCTAssertNotEqual(attributes[.protectionKey] as? FileProtectionType, .complete)
        let storage = Fixtures.storage()
        let folder = AcceleratorGate.dispatchFolder(storage: storage)
        defer { AcceleratorGate.release(folder) }
        var isFolder: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path, isDirectory: &isFolder) && isFolder.boolValue)
        // read back from the file system: on a device the folder, and a package folder the Core writes in it (made here
        // with no class of its own, so it takes the folder's), carry the class; macOS keeps none
        let package = folder.appendingPathComponent("0123456789abcdef.mlmodelc", isDirectory: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        try Data("program".utf8).write(to: package.appendingPathComponent("model.mil"))
        for url in [folder, package, package.appendingPathComponent("model.mil")] {
            let now = try FileManager.default.attributesOfItem(atPath: url.path)[.protectionKey] as? FileProtectionType
            #if os(iOS) && !targetEnvironment(simulator)
            XCTAssertEqual(now, .completeUntilFirstUserAuthentication, url.lastPathComponent)
            #else
            XCTAssertNotEqual(now, .complete, url.lastPathComponent)
            #endif
        }
        // no other place asks `complete` of the dispatch folder
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/TajweedFormer/Protected/CoreExtras.swift")
        // (the sources are on the Mac, not on a device the tests run on)
        if let text = try? String(contentsOf: sources, encoding: .utf8) {
            XCTAssertNil(text.range(of: "FileProtectionType.complete]"), "no folder of the Core's is made `complete`")
        }
    }
}
