import XCTest
@testable import HighballKit

final class ProcessTableIdleTests: XCTestCase {
    private let prefix = "/Users/me/Library/Application Support/Highball/bottles/games"
    private let server = "/private/tmp/.wine-501/server-100000f-1db1d89"

    func testWinePlumbingAndServicesAreIdle() {
        // services.exe, winedevice, plugplay, rpcss, svchost work in drive_c/windows, explorer in
        // system32, a Windows service (RockstarService.exe) in drive_c/windows too (measured).
        let cwds = [server, prefix + "/drive_c/windows", prefix + "/drive_c/windows",
                    prefix + "/drive_c/windows/system32", prefix + "/drive_c/windows"]
        XCTAssertTrue(ProcessTable.isIdle(workingDirectories: cwds, prefix: prefix, serverDirectory: server))
    }

    func testNoProcessesIsIdle() {
        XCTAssertTrue(ProcessTable.isIdle(workingDirectories: [], prefix: prefix, serverDirectory: server))
    }

    func testAProgramInItsOwnFolderIsNotIdle() {
        let cwds = [server, prefix + "/drive_c/windows", prefix + "/drive_c/Program Files/Rockstar Games/Launcher"]
        XCTAssertFalse(ProcessTable.isIdle(workingDirectories: cwds, prefix: prefix, serverDirectory: server))
    }

    func testASteamClientIsNotIdle() {
        let cwds = [server, prefix + "/drive_c/windows", prefix + "/drive_c/Program Files (x86)/Steam"]
        XCTAssertFalse(ProcessTable.isIdle(workingDirectories: cwds, prefix: prefix, serverDirectory: server))
    }

    func testAFolderNamedLikeWindowsOutsideItIsNotIdle() {
        // "drive_c/windowsgame" must not pass as "drive_c/windows".
        let cwds = [prefix + "/drive_c/windowsgame"]
        XCTAssertFalse(ProcessTable.isIdle(workingDirectories: cwds, prefix: prefix, serverDirectory: server))
    }

    func testServerWithoutDirectoryStillClassifies() {
        XCTAssertTrue(ProcessTable.isIdle(workingDirectories: [prefix + "/drive_c/windows"], prefix: prefix, serverDirectory: nil))
        XCTAssertFalse(ProcessTable.isIdle(workingDirectories: [server], prefix: prefix, serverDirectory: nil))
    }
}

final class ProcessTablePlumbingTests: XCTestCase {
    private let prefix = "/Users/me/Library/Application Support/Highball/bottles/games"

    func testWindowsSystemProcessesArePlumbing() {
        XCTAssertTrue(ProcessTable.isPlumbing(executable: "C:\\windows\\system32\\services.exe", workingDirectory: prefix + "/drive_c/windows", prefix: prefix))
        XCTAssertTrue(ProcessTable.isPlumbing(executable: "C:\\windows\\system32\\explorer.exe", workingDirectory: prefix + "/drive_c/windows/system32", prefix: prefix))
    }

    func testTheServerIsPlumbingWhereverItWorks() {
        XCTAssertTrue(ProcessTable.isPlumbing(executable: "/e/engine/bin/wineserver", workingDirectory: "/private/tmp/.wine-501/server-1-2", prefix: prefix))
    }

    func testAWindowsServiceCountsAsPlumbingByItsWorkingDirectory() {
        // Rockstar's service is started by services.exe in drive_c/windows (measured 2026-09-18).
        XCTAssertTrue(ProcessTable.isPlumbing(executable: "C:\\Program Files\\Rockstar Games\\Launcher\\RockstarService.exe", workingDirectory: prefix + "/drive_c/windows", prefix: prefix))
    }

    func testAProgramInItsOwnFolderIsNotPlumbing() {
        XCTAssertFalse(ProcessTable.isPlumbing(executable: "C:\\Program Files (x86)\\Steam\\steam.exe", workingDirectory: prefix + "/drive_c/Program Files (x86)/Steam", prefix: prefix))
        XCTAssertFalse(ProcessTable.isPlumbing(executable: "C:/ProgramData/Battle.net/Agent/Agent.exe", workingDirectory: prefix + "/drive_c/ProgramData/Battle.net/Agent", prefix: prefix))
    }
}

final class PinOwnershipTests: XCTestCase {
    private let steam = Pin(name: "Steam", path: "Program Files (x86)/Steam/steam.exe", arguments: [], environment: ["WINEMSYNC": "0", "WINEESYNC": "0"], renderer: nil)
    private let rockstar = Pin(name: "Rockstar Launcher", path: "Program Files/Rockstar Games/Launcher/Launcher.exe", arguments: [], environment: [:], renderer: .dxvk)

    func testAHelperUnderThePinnedFolderBelongsToThePin() {
        XCTAssertEqual(Bottle.pin(owning: "C:\\Program Files (x86)\\Steam\\bin\\cef\\cef.win7x64\\steamwebhelper.exe", in: [steam, rockstar])?.name, "Steam")
        XCTAssertEqual(Bottle.pin(owning: "C:\\Program Files (x86)\\Steam\\steam.exe", in: [steam, rockstar])?.name, "Steam")
    }

    func testAProgramElsewhereBelongsToNoPin() {
        XCTAssertNil(Bottle.pin(owning: "C:\\Program Files\\Rockstar Games\\Social Club\\SocialClubHelper.exe", in: [steam]))
        XCTAssertNil(Bottle.pin(owning: "C:\\windows\\system32\\services.exe", in: [steam, rockstar]))
    }

    func testForwardSlashesAndCaseDoNotMatter() {
        XCTAssertEqual(Bottle.pin(owning: "c:/program files/rockstar games/launcher/RockstarService.exe", in: [steam, rockstar])?.name, "Rockstar Launcher")
    }

    /// A pin on another program in the same folder, with a longer path, used to own steam.exe, and `bottle ps` then
    /// judged Steam against the environment's msync instead of the Steam pin's sync off (2026-12-26).
    func testTheProgramsOwnPinWinsInASharedFolder() {
        let uninstall = Pin(name: "Steam uninstaller", path: "Program Files (x86)/Steam/uninstall.exe", arguments: [], environment: [:], renderer: nil)
        for pins in [[steam, uninstall], [uninstall, steam]] {
            XCTAssertEqual(Bottle.pin(owning: "C:\\Program Files (x86)\\Steam\\steam.exe", in: pins)?.name, "Steam")
            XCTAssertEqual(Bottle.pin(owning: "C:\\Program Files (x86)\\Steam\\uninstall.exe", in: pins)?.name, "Steam uninstaller")
            XCTAssertEqual(Bottle.pin(owning: "c:/program files (x86)/steam/STEAM.EXE", in: pins)?.name, "Steam")
            XCTAssertEqual(Bottle.pin(owning: "\\\\?\\C:\\Program Files (x86)\\Steam\\steam.exe", in: pins)?.name, "Steam")
            // The Mac path `highball run` starts it from.
            XCTAssertEqual(Bottle.pin(owning: "/Users/a/Highball/bottles/b/drive_c/Program Files (x86)/Steam/steam.exe", in: pins)?.name, "Steam")
        }
    }

    /// A helper is no pin's own program, and any pin of its folder can have started it, so `bottle ps` judges it
    /// against each of them, in pin order. Before, the longer path won, and steamwebhelper.exe was judged against the
    /// uninstaller pin, without the Steam pin's sync off.
    func testAHelperInASharedFolderBelongsToEveryPinThere() {
        let uninstall = Pin(name: "Steam uninstaller", path: "Program Files (x86)/Steam/uninstall.exe", arguments: [], environment: [:], renderer: nil)
        let helper = "C:\\Program Files (x86)\\Steam\\bin\\cef\\cef.win7x64\\steamwebhelper.exe"
        XCTAssertEqual(Bottle.pins(owning: helper, in: [uninstall, steam, rockstar]).map(\.name), ["Steam uninstaller", "Steam"])
        XCTAssertEqual(Bottle.pins(owning: helper, in: [steam, uninstall]).map(\.name), ["Steam", "Steam uninstaller"])
        XCTAssertEqual(Bottle.pins(owning: "C:\\Program Files (x86)\\Steam\\steam.exe", in: [uninstall, steam]).map(\.name), ["Steam"])
        XCTAssertEqual(Bottle.pins(owning: "C:\\windows\\system32\\services.exe", in: [uninstall, steam]).map(\.name), [])
    }

    /// A pin whose path only ends another program's path is not that program: C:\Steam\steam.exe is not
    /// C:\Program Files (x86)\Steam\steam.exe, so the pin whose folder holds it keeps it.
    func testTheProgramIsMatchedFromTheDrivesRoot() {
        let uninstall = Pin(name: "Steam uninstaller", path: "Program Files (x86)/Steam/uninstall.exe", arguments: [], environment: [:], renderer: nil)
        let rootSteam = Pin(name: "C Steam", path: "Steam/steam.exe", arguments: [], environment: [:], renderer: nil)
        XCTAssertEqual(Bottle.pins(owning: "C:\\Program Files (x86)\\Steam\\steam.exe", in: [rootSteam, uninstall]).map(\.name), ["Steam uninstaller"])
        XCTAssertEqual(Bottle.pin(owning: "C:\\Steam\\steam.exe", in: [uninstall, rootSteam])?.name, "C Steam")
    }

    /// Nested pins: the deepest folder owns what runs inside it, even when a pin higher up has a longer path.
    func testTheDeepestFolderOwnsAHelper() {
        let game = Pin(name: "Game", path: "Program Files (x86)/Steam/steamapps/common/G/g.exe", arguments: [], environment: [:], renderer: .dxvk)
        let long = Pin(name: "Long", path: "Program Files (x86)/Steam/a-tool-whose-name-is-longer-than-the-game-path.exe", arguments: [], environment: [:], renderer: nil)
        XCTAssertEqual(Bottle.pin(owning: "C:\\Program Files (x86)\\Steam\\steamapps\\common\\G\\crashpad.exe", in: [long, steam, game])?.name, "Game")
        XCTAssertEqual(Bottle.pin(owning: "C:\\Program Files (x86)\\Steam\\steamapps\\common\\G\\g.exe", in: [long, game, steam])?.name, "Game")
        XCTAssertEqual(Bottle.pin(owning: "C:\\Program Files (x86)\\Steam\\steam.exe", in: [long, game, steam])?.name, "Steam")
    }
}
