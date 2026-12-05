import XCTest
@testable import HighballKit

/// Local archives exercise the shared installer without downloading or running Wine.
final class EngineInstallContractTests: XCTestCase {
    private func fixture(complete: Bool = true) throws -> (EngineStore, EngineManifest) {
        let root = FileManager.default.temporaryDirectory.appending(path: "hb-engine-contract-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "source")
        let files = complete ? InstalledEngine.requiredFiles : ["engine/bin/wine"]
        for file in files {
            let url = source.appending(path: file)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("fixture".utf8).write(to: url)
        }
        let archive = root.appending(path: "wine.tar.gz")
        try Shell.run("/usr/bin/tar", ["-czf", archive.path, "-C", source.path, "engine"])
        let store = EngineStore(paths: HighballPaths(home: root.appending(path: "home")))
        let manifest = EngineManifest(id: "contract-engine-r1", displayName: "Contract engine", arch: "x86_64", minMacOS: "14.0",
                                      components: ["wine": .init(kind: "engine", url: archive, sha256: try store.sha256(of: archive),
                                                                 extract: .init(subpath: "engine", into: "engine"))])
        return (store, manifest)
    }

    func testCompleteEngineCanBeInstalledAndRepairedUnderTheSameID() async throws {
        let (store, manifest) = try fixture()
        let installed = try await store.install(manifest)
        XCTAssertTrue(installed.isComplete)
        var repair = manifest
        repair.displayName = "Repaired engine"
        let repaired = try await store.install(repair)
        XCTAssertEqual(repaired.id, installed.id)
        XCTAssertEqual(repaired.displayName, "Repaired engine")
        XCTAssertTrue(repaired.isComplete)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.paths.engines.path), [manifest.id])
    }

    func testIncompleteArchiveNeverBecomesInstalled() async throws {
        let (store, manifest) = try fixture(complete: false)
        do {
            _ = try await store.install(manifest)
            XCTFail("an incomplete Wine tree must not be installed")
        } catch { XCTAssertTrue(String(describing: error).contains("incomplete"), "\(error)") }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.paths.engines.path), [])
        XCTAssertTrue(try store.installedEngines().isEmpty)
    }

    func testIncompleteRepairPreservesTheExistingEngineAndRemovesStaging() async throws {
        let (store, manifest) = try fixture()
        let installed = try await store.install(manifest)
        let saved = try Data(contentsOf: installed.root.appending(path: "manifest.json"))
        let (_, incomplete) = try fixture(complete: false)
        do {
            _ = try await store.install(incomplete)
            XCTFail("an incomplete repair must not replace a working engine")
        } catch { XCTAssertTrue(String(describing: error).contains("incomplete"), "\(error)") }
        XCTAssertEqual(try Data(contentsOf: installed.root.appending(path: "manifest.json")), saved)
        XCTAssertTrue(installed.isComplete)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.paths.engines.path), [manifest.id])
    }

    func testInvalidRepairPreservesTheExistingEngine() async throws {
        let (store, manifest) = try fixture()
        let installed = try await store.install(manifest)
        let saved = try Data(contentsOf: installed.root.appending(path: "manifest.json"))
        var invalid = manifest
        invalid.components = [:]
        do {
            _ = try await store.install(invalid)
            XCTFail("a manifest without Wine must not replace a working engine")
        } catch { XCTAssertTrue(String(describing: error).contains("Wine component"), "\(error)") }
        XCTAssertEqual(try Data(contentsOf: installed.root.appending(path: "manifest.json")), saved)
        XCTAssertTrue(installed.isComplete)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.paths.engines.path), [manifest.id])
    }
}
