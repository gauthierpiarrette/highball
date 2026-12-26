import XCTest
@testable import HighballKit

final class SessionMarkersTests: XCTestCase {
    func testExecutableMarkerIsTheFileName() {
        let m = SessionWatch.markers(executable: URL(fileURLWithPath: "/b/drive_c/Games/Warframe/Tools/Launcher.exe"))
        XCTAssertEqual(m, ["Launcher.exe"])
        let ps = #"  123 ?? 0:01.00 C:\Games\Warframe\Tools\Launcher.exe -cluster:public"#
        XCTAssertTrue(SessionWatch.isAlive(markers: m, ps: ps))
        XCTAssertFalse(SessionWatch.isAlive(markers: m, ps: "  9 ?? 0:00.10 C:\\windows\\system32\\services.exe"))
    }

    /// Wine's own programs and Steam's helper, as ps printed them from a live environment (conhost's
    /// arguments cut short), with Epic's launcher, the old false match of `Launcher.exe`.
    private let wineAndSteam = #"""
          PID   TT  STAT      TIME COMMAND
        80001   ??  S      0:00.10 C:\windows\system32\plugplay.exe
        80002   ??  S      0:00.10 C:\windows\system32\winedevice.exe
        80003   ??  S      0:00.10 C:\windows\system32\svchost.exe -k LocalServiceNetworkRestricted
        80004   ??  S      0:00.10 C:\windows\system32\services.exe
        80005   ??  S      0:00.10 C:\windows\system32\explorer.exe /desktop
        80006   ??  S      0:00.10 C:\windows\system32\conhost.exe --unix
        80007   ??  S      0:00.10 C:\Program Files (x86)\Steam\bin\x86launcher.exe
        80008   ??  S      0:00.10 C:\Program Files (x86)\Epic Games\Launcher\Portal\Binaries\Win64\EpicGamesLauncher.exe
        """#
    private let fileNameMarkers = ["Play.exe", "Device.exe", "Host.exe", "Services.exe", "Explorer.exe", "Launcher.exe"]

    /// A marker that is a file name (a pin's, an Epic game's, GOG's list) matches a whole name
    /// outside Windows' own folder only. As substrings these six matched the lines above, so a
    /// launch handed off at once, its session never ended and Stop ended Wine's services.
    func testAFileNameMarkerIsNeverWinesOwnProgramOrPartOfAnotherName() {
        for marker in fileNameMarkers {
            XCTAssertFalse(SessionWatch.isAlive(markers: [marker], ps: wineAndSteam), marker)
            XCTAssertFalse(SessionWatch.isAlive(markers: [marker], excluding: ["unrelated.exe"], ps: wineAndSteam), marker)
            let session = GameSession(title: "Pin", bottleName: "Games", appid: nil, markers: [marker])
            XCTAssertFalse(SessionWatch.isAlive(session, names: [marker.lowercased()], ps: wineAndSteam), marker)
            XCTAssertTrue(SessionWatch.programNames(session, ps: wineAndSteam).isEmpty, marker)
            let processes = wineAndSteam.split(separator: "\n").dropFirst().enumerated().map { index, line in
                ProcessFacts(pid: pid_t(index + 1), arguments: line.split(separator: " ").dropFirst(4).map(String.init),
                             workingDirectory: "/b/drive_c/windows", isWine: true)
            }
            XCTAssertEqual(processes.count, 8)
            XCTAssertTrue(SessionWatch.gamePIDs(session.rule, among: processes).isEmpty, "Stop leaves them alone: \(marker)")
            XCTAssertTrue(SessionWatch.programNames(session.rule, among: processes).isEmpty, marker)
        }
    }

    func testAFileNameMarkerStillFindsTheProgram() {
        for marker in fileNameMarkers {
            for line in [#"  123 ?? S 0:01.00 C:\Games\Foo\\#(marker)"#,
                         #"  123 ?? S 0:01.00 "Z:\Users\x\Foo\\#(marker)" -arg"#,
                         #"  123 ?? S 0:01.00 Z:/Users/x/Foo/\#(marker.lowercased())"#,
                         #"\#(marker) -windowed"#, #"  123 ?? S 0:01.00 \#(marker)"#, #"  123 ?? S 0:01.00 D:\#(marker)"#] {
                XCTAssertTrue(SessionWatch.isAlive(markers: [marker], ps: wineAndSteam + "\n" + line), line)
                XCTAssertTrue(SessionWatch.isAlive(markers: [marker], excluding: ["unrelated.exe"], ps: line), line)
            }
            let game = ProcessFacts(pid: 9, arguments: [#"C:\Games\Foo\\#(marker)"#, "-x"], workingDirectory: nil, isWine: true)
            XCTAssertTrue(SessionWatch.isGameProcess(game, rule: GameProcessRule(markers: [marker])), marker)
            XCTAssertTrue(SessionWatch.isGameProcess(ProcessFacts(pid: 9, arguments: [marker], workingDirectory: nil, isWine: true),
                                                     rule: GameProcessRule(markers: [marker])), marker)
        }
        XCTAssertFalse(SessionWatch.isAlive(markers: ["Launcher.exe"], ps: #"  1 ?? S 0:00 C:\Program Files\Epic Games\Launcher\Portal\Binaries\Win64\EpicGamesLauncher.exe"#),
                       "Epic's launcher is not a pin named Launcher.exe")
        XCTAssertTrue(SessionWatch.isAlive(markers: ["Launcher.exe"], ps: #"  1 ?? S 0:00 C:\Program Files\Rockstar Games\Launcher\Launcher.exe -minmodeApp=gta5"#),
                      "highball-db's Rockstar pin")
        XCTAssertTrue(SessionWatch.isAlive(markers: ["Game.exe"], ps: #"  1 ?? S 0:00 C:\Windows Games\Foo\Game.exe"#),
                      "a folder whose name starts like Windows' is not Windows' own")
    }

    /// A marker that is a path keeps matching anywhere on the line, repeated separators as one.
    func testAPathMarkerStillMatchesWithDoubledSeparators() {
        let markers = SessionWatch.markers(installdir: "Foo")
        XCTAssertTrue(SessionWatch.isAlive(markers: markers, ps: #"  1 ?? S 0:00 Z:\\Lib\\steamapps\\common\\Foo\\Foo.exe"#))
        XCTAssertTrue(SessionWatch.isAlive(markers: markers, ps: "  1 ?? S 0:00 /Volumes/D//steamapps//common//Foo//Foo.exe"))
        XCTAssertFalse(SessionWatch.isAlive(markers: markers, ps: wineAndSteam))
    }

    /// A program in Windows' own folder is marked by its path there, so a pin to one is found and
    /// Wine's other programs are not.
    func testAProgramInWindowsOwnFolderIsMarkedByItsPath() {
        let regedit = SessionWatch.markers(executable: URL(fileURLWithPath: "/b/drive_c/windows/regedit.exe"))
        XCTAssertEqual(regedit, [#"\windows\regedit.exe"#, "drive_c/windows/regedit.exe"])
        XCTAssertTrue(SessionWatch.isAlive(markers: regedit, ps: #"  1 ?? S 0:00 C:\windows\regedit.exe"#))
        XCTAssertFalse(SessionWatch.isAlive(markers: regedit, ps: wineAndSteam))
        let explorer = SessionWatch.markers(executable: URL(fileURLWithPath: "/b/drive_c/windows/system32/explorer.exe"))
        XCTAssertTrue(SessionWatch.isAlive(markers: explorer, ps: wineAndSteam), "a pin to Wine's Explorer is Wine's Explorer")
        XCTAssertEqual(SessionWatch.markers(executable: URL(fileURLWithPath: "/b/drive_c/Games/windows/Play.exe")), ["Play.exe"])
    }

    /// A pin starts its program by the Mac path, and Wine shows that path in ps (ping.exe from
    /// drive_c/windows/system32 on Wine 11 r35). With the Windows spelling alone the handoff wait
    /// never saw the program and said it never started, and Stop found nothing.
    func testAPinInWindowsOwnFolderIsFoundByItsMacPath() {
        let bottle = "/Users/x/Library/Application Support/Highball/bottles/Games/drive_c"
        let ping = SessionWatch.markers(executable: URL(fileURLWithPath: bottle + "/windows/system32/ping.exe"))
        XCTAssertEqual(ping, [#"\windows\system32\ping.exe"#, "drive_c/windows/system32/ping.exe"])
        let line = "  4242 ??  S      0:00.01 \(bottle)/windows/system32/ping.exe -n 120 127.0.0.1"
        XCTAssertTrue(SessionWatch.isAlive(markers: ping, ps: wineAndSteam + "\n" + line))
        XCTAssertTrue(SessionWatch.isAlive(markers: ping, excluding: ["unrelated.exe"], ps: line))
        XCTAssertFalse(SessionWatch.isAlive(markers: ping, ps: wineAndSteam))
        let process = ProcessFacts(pid: 4242, arguments: [bottle + "/windows/system32/ping.exe", "-n", "120", "127.0.0.1"],
                                   workingDirectory: bottle + "/windows/system32", isWine: true)
        XCTAssertEqual(SessionWatch.gamePIDs(GameProcessRule(markers: ping), among: [process]), [4242], "Stop finds it")

        // A pin elsewhere, started the same way, is still found by its file name, and a file name
        // marker is not a program of Windows' folder in this spelling either.
        let probe = SessionWatch.markers(executable: URL(fileURLWithPath: bottle + "/Games/Probe/probe.exe"))
        XCTAssertEqual(probe, ["probe.exe"])
        XCTAssertTrue(SessionWatch.isAlive(markers: probe, ps: "  4243 ??  S      0:00.01 \(bottle)/Games/Probe/probe.exe"))
        XCTAssertFalse(SessionWatch.isAlive(markers: ["Ping.exe"], ps: line))
    }

    /// A program's path marker names that program, not a folder, so an `.exe` among its arguments
    /// is never learned as the game's name (it would keep the session alive by any such program).
    func testAProgramPathMarkerTeachesNoNames() {
        let cmd = SessionWatch.markers(executable: URL(fileURLWithPath: "/b/drive_c/windows/system32/cmd.exe"))
        let session = GameSession(title: "Pin", bottleName: "Games", appid: nil, markers: cmd)
        for line in [#"  1 ?? S 0:00 /b/drive_c/windows/system32/cmd.exe /c C:\Games\Foo\setup.exe"#,
                     #"  1 ?? S 0:00 C:\windows\system32\cmd.exe /c C:\Games\Foo\setup.exe"#] {
            XCTAssertTrue(SessionWatch.isAlive(session, ps: line), line)
            XCTAssertTrue(SessionWatch.programNames(session, ps: line).isEmpty, line)
        }
        let process = ProcessFacts(pid: 1, arguments: [#"C:\windows\system32\cmd.exe"#, "/c", #"C:\Games\Foo\setup.exe"#],
                                   workingDirectory: "/b/drive_c/windows/system32", isWine: true)
        XCTAssertTrue(SessionWatch.programNames(session.rule, among: [process]).isEmpty)
    }

    /// highball#879: a Steam folder named in Chinese never matched, because ps without a UTF-8
    /// locale prints those bytes as escapes. The test process is put in the C locale, as an app
    /// started from Finder is, and the process list must still carry the name as it is.
    func testTheProcessListKeepsNamesOutsideASCII() throws {
        let name = "steamapps\\common\\Sense 不祥的预感 Démo\\"
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sh")
        child.arguments = ["-c", "sleep 5; true", name]   // a lone command would be exec'd, dropping the name
        try child.run()
        defer { child.terminate() }
        let saved = ProcessInfo.processInfo.environment["LC_ALL"]
        setenv("LC_ALL", "C", 1)
        defer { if let saved { setenv("LC_ALL", saved, 1) } else { unsetenv("LC_ALL") } }
        XCTAssertTrue(SessionWatch.currentProcessList().contains(name))
        XCTAssertTrue(SessionWatch.isAlive(markers: [name], ps: SessionWatch.currentProcessList()))
    }
}
