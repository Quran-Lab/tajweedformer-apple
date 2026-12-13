import Foundation
import XCTest
@testable import TajweedFormer

/// SDK 4.0.2: `reference.fetch()` says why it failed. A download or lease failure is its own error by contract 24.4
/// (`needs_connection` when no request got an answer, `download_failed` when a server answered), with its cause; 4.0.1
/// said `reference_missing` with no cause, reported as verify/missing. Each `reference_missing` names where it came
/// from in its cause's `errorCode`. (The model opening again after the table's install needs the Core and a real
/// model: the self-test app's run on the Mac checks it, model(), fetch() and units() with no take in between.)
final class ReferenceFetchTests: XCTestCase {
    typealias Download = @Sendable (ModelFolder, ModelManifest.File) async throws -> Void

    static func reference(download: Download?) throws -> ModelReference {
        let m = OneRequestPerFileTests.manifest()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("reference-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let folder = ModelFolder(id: ModelID("v4.0", repository: "Quran-Lab/test"), directory: dir, manifest: m,
                                 vocabulary: Vocabulary(symbols: (0..<38).map { "t\($0)" }, blank: 0), verifiedFiles: [],
                                 coreMLProblem: "test")
        let file = try XCTUnwrap(folder.referenceFile)
        return ModelReference(folder: folder, file: file, download: download)
    }

    func testAFetchWithNoNetworkIsNeedsConnectionWithItsCause() async throws {
        let r = try Self.reference { (_: ModelFolder, _: ModelManifest.File) async throws -> Void in
            throw RecognizerError.offline("the download did not start: the connection is offline [NSURLErrorDomain -1009]")
        }
        do {
            try await r.fetch()
            XCTFail("no network: the fetch fails")
        } catch {
            XCTAssertEqual(error.code, "needs_connection", "\(error)")
            XCTAssertEqual(error.cause?.stage, "download")
            XCTAssertEqual(error.cause?.reason, "network")
        }
    }

    func testAFetchAServerRefusedIsDownloadFailed() async throws {
        let r = try Self.reference { (_: ModelFolder, _: ModelManifest.File) async throws -> Void in
            throw RecognizerError.offline("the download failed: HTTP 503")
        }
        do {
            try await r.fetch()
            XCTFail("a 503: the fetch fails")
        } catch {
            XCTAssertEqual(error.code, "download_failed", "\(error)")
            XCTAssertEqual(error.cause?.stage, "download")
            XCTAssertEqual(error.cause?.httpStatus, 503)
        }
    }

    /// SDK 4.1.1: the build's own table is installed between takes. When a take on the model outlasts the call's wait
    /// (`ModelUpdater.appTakeWait`, the install's `sessionActive`), fetch() is `session_open`, never a download's failure.
    /// To 4.1.0 it was `download_failed` (download, other), "when the network is back": an app recording with no pause got
    /// it on every try (the public repository's issue 2, on 4.0.5).
    func testAFetchDuringATakeThatOutlastsTheWaitIsSessionOpen() async throws {
        let r = try Self.reference { (_: ModelFolder, _: ModelManifest.File) async throws -> Void in
            throw RecognizerError.sessionActive
        }
        do {
            try await r.fetch()
            XCTFail("a take still running: the table is not installed now")
        } catch {
            XCTAssertEqual(error.code, "session_open", "\(error)")
            XCTAssertNotEqual(error.cause?.stage, "download")
            XCTAssertFalse(r.isDownloaded)
        }
        // the take has ended: the next fetch() installs it
        let next = try Self.reference { (_: ModelFolder, _: ModelManifest.File) async throws -> Void in }
        do {
            try await next.fetch()
            XCTFail("the stand-in download wrote no file")
        } catch {
            XCTAssertEqual(error.code, "reference_missing", "\(error)")
        }
    }

    /// SDK 4.1.1: a fetch whose task the app cancelled is `cancelled`, not a failed download.
    func testACancelledFetchIsCancelled() async throws {
        let r = try Self.reference { (_: ModelFolder, _: ModelManifest.File) async throws -> Void in
            throw RecognizerError.cancelled
        }
        do {
            try await r.fetch()
            XCTFail("cancelled")
        } catch {
            XCTAssertEqual(error.code, "cancelled", "\(error)")
        }
    }

    func testEachReferenceMissingNamesWhereItCameFrom() async throws {
        let r = try Self.reference(download: nil)
        do {
            _ = try r.units(surah: 1, ayah: 1)
            XCTFail("not fetched")
        } catch {
            XCTAssertEqual(error.code, "reference_missing")
            XCTAssertEqual(error.cause?.errorCode, "not_fetched")
        }
        do {
            try await r.fetch()
            XCTFail("no Client to fetch it through")
        } catch {
            XCTAssertEqual(error.code, "reference_missing")
            XCTAssertEqual(error.cause?.errorCode, "download")
        }
    }
}
