import XCTest
@testable import HighballKit

final class SteamLoopbackTests: XCTestCase {
    private let engine = "x64-sikarugir10.0_6-r31"
    private let os = OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 1)
    private let library = URL(fileURLWithPath: #filePath)

    func testCLISymlinkUsesTheEnclosingApp() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        let contents = root.appending(path: "Highball.app/Contents")
        let executable = contents.appending(path: "MacOS/Highball")
        let link = root.appending(path: "highball")
        try fm.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try Data().write(to: executable)
        try fm.createSymbolicLink(at: link, withDestinationURL: executable)
        let expected = contents.resolvingSymlinksInPath().appending(path: "Frameworks/libhbsteamloopback.dylib")
        XCTAssertEqual(SteamLoopback.bundledLibrary(executable: link)?.path, expected.path)
        XCTAssertEqual(SteamLoopback.bundledLibrary(executable: executable)?.path, expected.path)
        XCTAssertNil(SteamLoopback.bundledLibrary(executable: library))
    }

    func testOnlyTheServerGetsTheExtraLibrary() throws {
        let client = ["DYLD_INSERT_LIBRARIES": "/audio.dylib:/other.dylib", "WINEMSYNC": "1", "WINEPREFIX": "/games"]
        let server = try XCTUnwrap(SteamLoopback.serverEnvironment(client, program: #"C:\Steam\Steam.exe"#,
                                                                   engineID: engine, os: os, library: library))
        XCTAssertEqual(server["DYLD_INSERT_LIBRARIES"], "\(library.path):/audio.dylib:/other.dylib")
        XCTAssertEqual(server["WINEMSYNC"], "1")
        XCTAssertEqual(server["WINEPREFIX"], "/games")
        XCTAssertEqual(client["DYLD_INSERT_LIBRARIES"], "/audio.dylib:/other.dylib")
        let wanted = try XCTUnwrap(SteamLoopback.serverEnvironment(client, program: "steam.exe",
                                                                   engineID: engine, os: os, library: library))
        XCTAssertNil(SteamRestart.reason(live: server, wanted: wanted, wantedRenderer: "dxmt"))
        XCTAssertNotNil(SteamRestart.reason(live: client, wanted: wanted, wantedRenderer: "dxmt"))
    }

    func testOnlySteamOnTheAffectedEngineAndMacOS() {
        func server(_ program: String, _ engineID: String, _ version: OperatingSystemVersion) -> [String: String]? {
            SteamLoopback.serverEnvironment([:], program: program, engineID: engineID, os: version, library: library)
        }
        XCTAssertEqual(server("/games/steam.exe", "x64-sikarugir10.0_6-r30", os)?["DYLD_INSERT_LIBRARIES"], library.path)
        XCTAssertNil(server("steamwebhelper.exe", engine, os))
        XCTAssertNil(server("notsteam.exe", engine, os))
        XCTAssertNil(server("cs2.exe", engine, os))
        XCTAssertNil(server("steam.exe", "x64-crossover26.3-r31", os))
        XCTAssertNil(server("steam.exe", engine, .init(majorVersion: 27, minorVersion: 2, patchVersion: 0)))
        XCTAssertNil(server("steam.exe", engine, .init(majorVersion: 27, minorVersion: 4, patchVersion: 0)))
    }

    func testOptOutAndMissingHelperLeaveWineAlone() {
        XCTAssertNil(SteamLoopback.serverEnvironment(["HB_STEAM_LOOPBACK": "0"], program: "steam.exe",
                                                     engineID: engine, os: os, library: library))
        XCTAssertNil(SteamLoopback.serverEnvironment([:], program: "steam.exe", engineID: engine,
                                                     os: os, library: library.appending(path: "missing")))
    }

    func testServerStartupFailureFallsBackToWine() {
        XCTAssertFalse(SteamLoopback.startServer(library.appending(path: "missing"), environment: [:]))
        XCTAssertFalse(SteamLoopback.startServer(URL(fileURLWithPath: "/usr/bin/false"), environment: [:]))
        XCTAssertTrue(SteamLoopback.startServer(URL(fileURLWithPath: "/usr/bin/true"), environment: [:]))
    }
}
