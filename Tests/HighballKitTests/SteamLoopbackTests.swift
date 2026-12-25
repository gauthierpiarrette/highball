import XCTest
@testable import HighballKit

final class SteamLoopbackTests: XCTestCase {
    func testOnlyTheServerGetsTheExtraLibrary() {
        let library = URL(fileURLWithPath: "/engine/frameworks/libhbsteamloopback.dylib")
        let client = ["DYLD_INSERT_LIBRARIES": "/audio.dylib:/other.dylib", "WINEMSYNC": "1", "WINEPREFIX": "/games"]
        let server = SteamLoopback.serverEnvironment(client, library: library)
        XCTAssertEqual(server["DYLD_INSERT_LIBRARIES"], "\(library.path):/audio.dylib:/other.dylib")
        XCTAssertEqual(server["WINEMSYNC"], "1")
        XCTAssertEqual(server["WINEPREFIX"], "/games")
        XCTAssertEqual(client["DYLD_INSERT_LIBRARIES"], "/audio.dylib:/other.dylib")
        XCTAssertEqual(SteamLoopback.serverEnvironment(server, library: library), server)
    }

    func testRestartIgnoresOnlyTheServerLibraryInEitherDirection() {
        let key = "DYLD_INSERT_LIBRARIES"
        let helper = "/engine/frameworks/libhbsteamloopback.dylib"
        let audio = "/engine/frameworks/libhbaudiobuf.dylib"
        let client = [key: audio]
        var server = [key: "\(helper):\(audio)"]
        server[SteamRestart.customEnvironmentKeysMarker] = SteamRestart.encodeCustomEnvironmentKeys([key], in: server)
        XCTAssertNil(SteamRestart.reason(live: server, wanted: client, wantedRenderer: "dxmt"))
        XCTAssertNil(SteamRestart.reason(live: client, wanted: server, wantedRenderer: "dxmt", custom: [key]))
        XCTAssertNil(SteamRestart.reason(live: [key: helper], wanted: [:], wantedRenderer: "dxmt"))
        XCTAssertNil(SteamRestart.reason(live: ["HB_STEAM_LOOPBACK": "0"], wanted: [:], wantedRenderer: "dxmt",
                                         custom: ["HB_STEAM_LOOPBACK"]))
        XCTAssertNotNil(SteamRestart.reason(live: server, wanted: [:], wantedRenderer: "dxmt"))
        XCTAssertNotNil(SteamRestart.reason(live: [key: helper + ".other"], wanted: [:], wantedRenderer: "dxmt"))
    }

    func testLateServerErrorDoesNotOverwriteTheExitLine() throws {
        let log = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try Data().write(to: log)
        defer { try? FileManager.default.removeItem(at: log) }
        let server = try WineRunner.appendHandle(for: log)
        let footer = try WineRunner.appendHandle(for: log)
        defer { try? server.close(); try? footer.close() }
        try server.write(contentsOf: Data("starting\n".utf8))
        try footer.write(contentsOf: Data("# exit=0\n".utf8))
        try server.write(contentsOf: Data("late error\n".utf8))
        XCTAssertEqual(try String(contentsOf: log, encoding: .utf8), "starting\n# exit=0\nlate error\n")
    }

    func testSteamStartsTheServerOnlyWhenTheEngineShipsTheFixAndTheBottleAllowsIt() async throws {
        let fm = FileManager.default
        let paths = HighballPaths(home: fm.temporaryDirectory.appending(path: UUID().uuidString))
        defer { try? fm.removeItem(at: paths.home) }
        let manifest = EngineManifest(id: "test", displayName: "Test", arch: "x86_64", minMacOS: "14.0", components: [:])
        let engine = InstalledEngine(manifest: manifest, root: paths.engine(manifest.id))
        let bottle = Bottle(url: paths.bottle("test"), settings: BottleSettings(name: "test", engineID: engine.id))
        let runner = WineRunner(paths: paths, engine: engine, bottle: bottle)
        for dir in [bottle.driveC, engine.frameworksDir, engine.wineBinary.deletingLastPathComponent()] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try fm.createSymbolicLink(at: engine.wineBinary, withDestinationURL: URL(fileURLWithPath: "/usr/bin/true"))
        // Stand in for wineserver so we can check what it inherited, through the launch log.
        let script = """
        #!/bin/sh
        echo "server soft=$(ulimit -Sn) hard=$(ulimit -Hn)" >&2
        test "$(ulimit -Sn)" = "$(ulimit -Hn)"
        """
        try script.write(to: engine.wineserverBinary, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: engine.wineserverBinary.path)
        func launch(_ program: String, extra: [String: String] = [:]) async throws -> String {
            let result = try await runner.run([program], renderer: .wined3d, extraEnvironment: extra)
            return try String(contentsOf: result.log, encoding: .utf8)
        }

        let missing = try await launch("steam.exe")
        XCTAssertFalse(missing.contains("loopback fix"))
        let lib = engine.frameworksDir.appending(path: "libhbsteamloopback.dylib")
        try Data().write(to: lib)
        XCTAssertEqual(engine.steamLoopbackLibrary, lib)
        XCTAssertNil(try bottle.environment(engine: engine, renderer: .wined3d)["DYLD_INSERT_LIBRARIES"])
        let disabled = try await launch("steam.exe", extra: ["HB_STEAM_LOOPBACK": "0"])
        let other = try await launch("steamwebhelper.exe")
        XCTAssertFalse(disabled.contains("loopback fix"))
        XCTAssertFalse(other.contains("loopback fix"))
        let enabled = try await launch("Steam.exe")
        XCTAssertTrue(enabled.contains("server soft="), enabled)
        XCTAssertTrue(enabled.contains("started wineserver with the Steam loopback fix"), enabled)
    }

    func testServerStartupFailureFallsBackToWine() {
        let missing = URL(fileURLWithPath: #filePath).appending(path: "missing")
        XCTAssertFalse(SteamLoopback.startServer(missing, environment: [:], log: .nullDevice))
        XCTAssertFalse(SteamLoopback.startServer(URL(fileURLWithPath: "/usr/bin/false"), environment: [:], log: .nullDevice))
    }
}
