import XCTest
@testable import HighballKit

/// A Steam game counts as running by its folder, not only by its command line (highball#629,
/// #879). The Ren'Py 6.99 to 7.3 launcher starts the real game with every backslash of its path
/// doubled and exits, so Synergia Demo's process never carried `steamapps\common\Synergia Demo\`.
final class SessionProcessFactsTests: XCTestCase {
    private let synergia = GameSession(title: "Synergia Demo", bottleName: "Games", appid: 1108830,
                                       markers: SessionWatch.markers(installdir: "Synergia Demo"))

    /// What ps prints for the game Ren'Py's launcher starts: its quote() doubles every backslash and
    /// Wine's build_argv keeps them (read from launch.c and dlls/ntdll/unix/process.c; a /bin/sh
    /// given this argument printed it the same way, 2026-12-26).
    private let doubled = #"""
          PID   TT  STAT      TIME COMMAND
        70001   ??  S      0:01.00 C:\Program Files (x86)\Steam\steam.exe -silent -applaunch 1108830
        70002   ??  S      0:03.00 Z:\\Volumes\\MEDIA_DEV\\roms\\steam\\steamapps\\common\\Synergia Demo\\lib\\windows-i686\\Synergia.exe
        """#

    func testDoubledSeparatorsStillCarryTheFolder() {
        XCTAssertTrue(SessionWatch.isAlive(synergia, ps: doubled))
        XCTAssertTrue(SessionWatch.isAlive(markers: SessionWatch.markers(installdir: "Synergia Demo"), ps: "1 ?? S 0:00 /Volumes/D//steamapps//common/Synergia Demo//x.exe"))
    }

    func testTheLaunchersChildTeachesItsName() {
        XCTAssertEqual(SessionWatch.programNames(synergia, ps: doubled), ["synergia.exe"])
    }

    /// Old Steam libraries spell the folder SteamApps, and Windows paths ignore case.
    func testSteamAppsCasingCounts() {
        let ps = #"1 ?? S 0:00 D:\SteamLibrary\SteamApps\common\Synergia Demo\Synergia.exe"#
        XCTAssertTrue(SessionWatch.isAlive(synergia, ps: ps))
    }

    func testAnotherFolderStartingWithTheSameNameIsAnotherGame() {
        let portal = GameSession(title: "Portal", bottleName: "Games", appid: 400, markers: SessionWatch.markers(installdir: "Portal"))
        XCTAssertFalse(SessionWatch.isAlive(portal, ps: #"1 ?? S 0:00 C:\Steam\steamapps\common\Portal 2\portal2.exe"#))
        XCTAssertFalse(SessionWatch.isAlive(portal, ps: #"1 ?? S 0:00 C:\Steam\steamapps\\common\\Portal 2\\portal2.exe"#))
    }

    func testNoInstallFolderMatchesNothing() {
        let unknown = GameSession(title: "U", bottleName: "Games", appid: 1, markers: SessionWatch.markers(installdir: ""))
        XCTAssertFalse(SessionWatch.isAlive(unknown, ps: #"1 ?? S 0:00 C:\Steam\steamapps\common\Portal 2\portal2.exe"#),
                       "an empty name must not turn into every game's folder once separators collapse")
    }

    // MARK: Process facts: command line and working directory, per environment

    /// A folder of this test's own, removed after it, where the game folders below are made.
    private var scratch: URL!
    /// The game's folder, named as in #879's log (the reporter's library sat on an external disk
    /// reached through Z:), with the two programs Ren'Py's launcher and its game run. Rule 4 counts
    /// a program named by a relative path only when its file is there.
    private var folder = ""

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory.appending(path: "hb-facts-\(UUID().uuidString)")
        folder = try files(["Synergia.exe", "lib/windows-i686/Synergia.exe"], in: "steam/steamapps/common/Synergia Demo")
    }

    override func tearDownWithError() throws {
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
    }

    /// Makes `names` (paths in the folder) as small files in a folder `under` the scratch folder,
    /// and returns the folder's path.
    @discardableResult
    private func files(_ names: [String], in under: String) throws -> String {
        let dir = scratch.appending(path: under)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for name in names {
            let file = dir.appending(path: name)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("MZ".utf8).write(to: file)
        }
        return dir.path
    }

    private var rule: GameProcessRule {
        GameProcessRule(markers: SessionWatch.markers(installdir: "Synergia Demo"), folders: [folder])
    }
    /// A process of the environment, a Wine one unless `wine` says otherwise.
    private func process(_ pid: pid_t, _ arguments: [String], cwd: String?, wine: Bool = true) -> ProcessFacts {
        ProcessFacts(pid: pid, arguments: arguments, workingDirectory: cwd, isWine: wine)
    }
    /// A ps listing with Steam and nothing that names the game's folder.
    private let steamOnly = #"""
          PID   TT  STAT      TIME COMMAND
        70001   ??  S      0:01.00 C:\Program Files (x86)\Steam\steam.exe -silent -applaunch 1108830
        70003   ??  S      0:42.00 Synergia.exe
        """#

    private let steamClient = #"70001   ??  S      0:01.00 C:\Program Files (x86)\Steam\steam.exe -silent -applaunch 1108830"#

    /// The case the ps text cannot see: a bare or relative command line, in the game's folder.
    func testAGameRunningInItsFolderIsRecognisedWithoutItsFolderOnItsCommandLine() {
        let bare = process(70003, ["Synergia.exe"], cwd: folder)
        XCTAssertTrue(SessionWatch.isGameProcess(bare, rule: rule))
        XCTAssertTrue(SessionWatch.isGameProcess(process(70004, [#"lib\windows-i686\Synergia.exe"#], cwd: folder + "/lib/windows-i686"), rule: rule),
                      "a relative command line, in a folder below the game's")
        let session = GameSession(title: "Synergia Demo", bottleName: "Games", appid: 1108830,
                                  markers: SessionWatch.markers(installdir: "Synergia Demo"), folders: [folder])
        XCTAssertFalse(SessionWatch.isAlive(session, names: [], ps: steamOnly), "the ps text alone misses it")
        XCTAssertTrue(SessionWatch.isRunning(session, names: [], ps: steamOnly, processes: [bare]))
        XCTAssertEqual(SessionWatch.gamePIDs(session.rule, among: [process(70001, [#"C:\Program Files (x86)\Steam\steam.exe"#, "-silent"], cwd: folder), bare]), [70003])
    }

    func testTheDoubledChildIsTheGameWhereverItWorks() {
        let child = process(70002, [#"Z:\\Volumes\\MEDIA_DEV\\roms\\steam\\steamapps\\common\\Synergia Demo\\lib\\windows-i686\\Synergia.exe"#], cwd: nil)
        XCTAssertTrue(SessionWatch.isGameProcess(child, rule: rule))
        XCTAssertEqual(SessionWatch.programNames(rule, among: [child]), ["synergia.exe"])
    }

    /// Wine moves a whole process into a folder it lists (NtQueryDirectoryFile's fchdir), so
    /// Steam reading a game's folder works in it for a moment. Steam is never the game.
    func testSteamsOwnProgramsInTheGamesFolderAreNotTheGame() {
        for arguments in [[#"C:\Program Files (x86)\Steam\steam.exe"#, "-silent"],
                          [#"C:\Program Files (x86)\Steam\bin\x86launcher.exe"#],
                          [#"C:\Program Files (x86)\Steam\bin\cef\cef.win7x64\steamwebhelper.exe"#, "--type=renderer"],
                          [#"C:\Program Files (x86)\Steam\steamservice.exe"#, "/RunAsService"],
                          [#"C:\Program Files\Steam\steam.exe"#],
                          ["C:\\Program", "Files", #"(x86)\Steam\bin\x86launcher.exe"#],
                          ["steam.exe", "-applaunch", "1108830"]] {
            XCTAssertFalse(SessionWatch.isGameProcess(process(9, arguments, cwd: folder), rule: rule, names: ["synergia.exe"]), "\(arguments)")
        }
        // A client process naming the game's folder on its line (a constructed case: the error
        // reporter given a dump in the folder) is still Steam's, so Stop never ends it.
        XCTAssertFalse(SessionWatch.isGameProcess(process(9, [#"C:\Program Files (x86)\Steam\steamerrorreporter.exe"#,
                                                              #"Z:\Volumes\MEDIA_DEV\roms\steam\steamapps\common\Synergia Demo\crash.dmp"#], cwd: nil), rule: rule))
        // Steam's helpers beside the client, by their full path or their file name, even once a
        // name matching theirs was learned.
        for arguments in [[#"C:\Program Files (x86)\Steam\bin\x86launcher.exe"#], ["x86launcher.exe"], ["x64launcher.exe"],
                          [#"C:\Program Files (x86)\Steam\gameoverlayui64.exe"#, "-pid", "70003"], ["gameoverlayui64.exe"]] {
            XCTAssertFalse(SessionWatch.isGameProcess(process(9, arguments, cwd: folder), rule: rule,
                                                      names: ["x86launcher.exe", "x64launcher.exe", "gameoverlayui64.exe"]), "\(arguments)")
            XCTAssertFalse(SessionWatch.isSteamGameProcess(process(9, arguments, cwd: folder)), "\(arguments)")
        }
        XCTAssertFalse(SessionWatch.isSteamGameProcess(process(9, [#"C:\Program Files (x86)\Steam\steam.exe"#], cwd: folder)))
        XCTAssertTrue(SessionWatch.isSteamGameProcess(process(10, ["Synergia.exe"], cwd: folder)))
        XCTAssertTrue(SessionWatch.isSteamGameProcess(process(11, ["DXSETUP.exe"], cwd: folder + "/_CommonRedist/DirectX/Jun2010")),
                      "an installer of the game still keeps Steam from being restarted under it")
        XCTAssertFalse(SessionWatch.isSteamGameProcess(process(12, ["notepad.exe"], cwd: "/b/drive_c/users/steamuser")))
    }

    /// Wine's own programs a game starts inherit its folder: the crash debugger, a console, cmd.
    func testWindowsOwnProgramsInTheGamesFolderAreNotTheGame() {
        for arguments in [[#"C:\windows\system32\winedbg.exe"#, "--auto", "12", "34"],
                          ["winedbg", "--auto", "12", "34"],
                          ["winedbg.exe", "--auto", "12", "34"],
                          [#"C:\windows\system32\conhost.exe"#, "--unix", "--width", "80"],
                          ["conhost.exe", "--unix"],
                          [#"C:\windows\system32\cmd.exe"#, "/c", "start.bat"],
                          ["cmd.exe", "/c", "start.bat"],
                          ["taskkill", "/F", "/IM", "Synergia.exe"],
                          ["timeout", "5"],
                          [#"C:\windows\syswow64\msiexec.exe"#, "/i", "x.msi"]] {
            XCTAssertFalse(SessionWatch.isGameProcess(process(9, arguments, cwd: folder), rule: rule), "\(arguments)")
        }
    }

    /// A program named by a full path counts by a marker only. Wine starts a program in its
    /// parent's current directory unless told otherwise and leaves it there, so a store client the
    /// game opened keeps working in the game's folder after the game quit (read from Wine's
    /// shell32 and ntdll, not measured), as does a mod manager listing it for a moment.
    func testAProgramNamedByAFullPathCountsByAMarkerOnly() {
        let names: Set<String> = ["synergia.exe"]
        for arguments in [[#"C:\Program Files (x86)\Ubisoft\Ubisoft Game Launcher\upc.exe"#, "uplay://launch/720/0"],
                          ["C:\\Program", "Files", #"(x86)\Ubisoft\Ubisoft Game Launcher\UplayWebCore.exe"#],
                          [#"C:\Program Files\Electronic Arts\EA Desktop\EA Desktop\EADesktop.exe"#],
                          [#"C:\Program Files\Rockstar Games\Launcher\Launcher.exe"#, "-minmodeApp=gta5"],
                          [#"C:\users\steamuser\AppData\Local\Programs\Paradox Interactive\launcher\Paradox Launcher.exe"#],
                          [#"C:\Program Files\Black Tree Gaming Ltd\Vortex\Vortex.exe"#],
                          [#"D:\Steam\bin\x86launcher.exe"#],
                          [#"\\?\C:\Tools\helper.exe"#],
                          ["/Applications/Utilities/helper.exe"]] {
            let client = process(9, arguments, cwd: folder)
            XCTAssertFalse(SessionWatch.isGameProcess(client, rule: rule, names: names), "\(arguments)")
            XCTAssertFalse(SessionWatch.isRunning(rule, names: names, ps: steamClient, processes: [client]), "\(arguments)")
            XCTAssertTrue(SessionWatch.gamePIDs(rule, names: names, among: [client]).isEmpty, "Stop leaves it alone: \(arguments)")
        }
        // The same program under the game's folder carries the marker and is the game.
        XCTAssertTrue(SessionWatch.isGameProcess(process(9, [#"Z:\Volumes\MEDIA_DEV\roms\steam\steamapps\common\Synergia Demo\Synergia.exe"#],
                                                         cwd: folder), rule: rule))
    }

    /// A Wine process in the folder that names its program by a bare or relative name is the game
    /// only when that file is in the folder. A program a game or a store opens by its bare name
    /// inherits the game's folder as its working directory, and its command line names nothing else.
    func testAProgramWhoseFileIsNotInTheFolderIsNotTheGame() throws {
        for name in ["notepad.exe", "hh.exe", "reg.exe", "powershell.exe", "winemenubuilder.exe", "gameoverlayui64.exe",
                     "upc.exe", "x86launcher.exe", #"lib\windows-i686\notepad.exe"#, #"lib\Synergia.exe"#] {
            let other = process(9, [name, "-x"], cwd: folder)
            XCTAssertFalse(SessionWatch.isGameProcess(other, rule: rule), name)
            XCTAssertTrue(SessionWatch.gamePIDs(rule, among: [other]).isEmpty, "Stop leaves it alone: \(name)")
        }
        try FileManager.default.createDirectory(atPath: folder + "/Mods.exe", withIntermediateDirectories: true)
        XCTAssertFalse(SessionWatch.isGameProcess(process(9, ["Mods.exe"], cwd: folder), rule: rule), "a folder is no program")
        XCTAssertTrue(SessionWatch.isGameProcess(process(9, ["SYNERGIA.EXE"], cwd: folder), rule: rule), "the file's name in another case")
        XCTAssertTrue(SessionWatch.isGameProcess(process(9, ["Synergia.exe"], cwd: folder + "/lib/windows-i686"), rule: rule),
                      "the file in the folder where it works")
    }

    /// The walk a case-sensitive volume needs, tried on the folder as it is: each name compared
    /// without case, a file at the end.
    func testTheWalkFindsAFileWhateverTheCaseOfItsNames() throws {
        let dir = try files(["Lib/Windows-i686/Synergia.exe"], in: "walk")
        XCTAssertTrue(SessionWatch.findsIgnoringCase(["lib", "windows-i686", "synergia.exe"], in: dir))
        XCTAssertFalse(SessionWatch.findsIgnoringCase(["lib", "synergia.exe"], in: dir))
        XCTAssertFalse(SessionWatch.findsIgnoringCase(["lib", "windows-i686"], in: dir), "a folder is no file")
        XCTAssertFalse(SessionWatch.findsIgnoringCase(["synergia.exe"], in: dir + "/missing"))
    }

    /// A relative path counts only where it leads into the folder.
    func testARelativePathCountsWhereItLeadsIntoTheFolder() {
        XCTAssertTrue(SessionWatch.isGameProcess(process(1, [#".\Synergia.exe"#], cwd: folder), rule: rule))
        XCTAssertTrue(SessionWatch.isGameProcess(process(1, [#"..\..\Synergia.exe"#], cwd: folder + "/lib/windows-i686"), rule: rule))
        XCTAssertFalse(SessionWatch.isGameProcess(process(1, [#"..\..\Ubisoft\upc.exe"#], cwd: folder), rule: rule))
        XCTAssertFalse(SessionWatch.isGameProcess(process(1, [#"..\..\..\Synergia.exe"#], cwd: folder + "/lib/windows-i686"), rule: rule))
        XCTAssertFalse(SessionWatch.isGameProcess(process(1, ["C:Synergia.exe"], cwd: folder), rule: rule), "a drive-relative path names a drive")
        XCTAssertFalse(SessionWatch.isGameProcess(process(1, ["Synergia"], cwd: folder), rule: rule), "no .exe, no Windows program shape")
    }

    /// A Terminal tab's shell or an editor can work in the game's folder without being the game.
    /// Apple's programs hide their environment and others have no WINEPREFIX (ProcessFacts.isWine),
    /// so whatever their command line looks like, the folder never makes them the game.
    func testAProgramThatIsNoWineProcessIsNeverTheGameByItsFolder() {
        for arguments in [["-zsh"], ["/bin/zsh"], ["/bin/sh"], ["vim", "config.ini"], ["tail", "-f", "log.txt"],
                          ["Synergia.exe"], [#"lib\windows-i686\Synergia.exe"#]] {
            let other = process(9, arguments, cwd: folder, wine: false)
            XCTAssertFalse(SessionWatch.isGameProcess(other, rule: rule), "\(arguments)")
            XCTAssertTrue(SessionWatch.gamePIDs(rule, among: [other]).isEmpty, "Stop leaves it alone: \(arguments)")
        }
    }

    /// A process whose command line could not be read (it exited, or was mid-exec, between the
    /// two reads) is no evidence of anything.
    func testAProcessWithoutACommandLineIsNotTheGame() {
        for wine in [true, false] {
            XCTAssertFalse(SessionWatch.isGameProcess(process(1, [], cwd: folder, wine: wine), rule: rule, names: ["synergia.exe", ".exe"]))
        }
        XCTAssertFalse(SessionWatch.isRunning(rule, names: ["synergia.exe"], ps: "", processes: [process(1, [], cwd: folder)]))
    }

    func testAnotherGamesFolderIsAnotherGame() throws {
        let common = scratch.appending(path: "b/drive_c/Program Files (x86)/Steam/steamapps/common").path + "/"
        try files(["hl2.exe", "bin/hl2.exe"], in: "b/drive_c/Program Files (x86)/Steam/steamapps/common/Portal")
        try files(["portal2.exe", "bin/hl2.exe"], in: "b/drive_c/Program Files (x86)/Steam/steamapps/common/Portal 2")
        let portal = GameProcessRule(markers: SessionWatch.markers(installdir: "Portal"), folders: [common + "Portal"])
        XCTAssertFalse(SessionWatch.isGameProcess(process(1, ["portal2.exe"], cwd: common + "Portal 2"), rule: portal))
        XCTAssertFalse(SessionWatch.isGameProcess(process(1, ["hl2.exe"], cwd: common + "Portal 2/bin"), rule: portal, names: ["hl2.exe"]),
                       "a name learned for Portal never claims a process in Portal 2's folder")
        XCTAssertTrue(SessionWatch.isGameProcess(process(1, ["hl2.exe"], cwd: common + "Portal"), rule: portal))
        XCTAssertTrue(SessionWatch.isGameProcess(process(1, ["hl2.exe"], cwd: common + "Portal/bin"), rule: portal))
    }

    func testCommonRedistInstallersDoNotCountByTheirFolder() {
        XCTAssertFalse(SessionWatch.isGameProcess(process(1, [#"C:\users\steamuser\Temp\{1F2E}\.be\VC_redist.x64.exe"#, "/install"],
                                                          cwd: folder + "/_CommonRedist/vcredist/2019"), rule: rule))
        XCTAssertFalse(SessionWatch.isGameProcess(process(1, [#"_CommonRedist\DirectX\Jun2010\DXSETUP.exe"#, "/silent"], cwd: folder), rule: rule))
    }

    func testCaseAndUnicodeFormsOfTheFolder() throws {
        let written = try files(["bin/Sense.exe"], in: "D/SteamLibrary/steamapps/common/Sense 不祥的预感 D\u{E9}mo")
        let sense = GameProcessRule(markers: SessionWatch.markers(installdir: "Sense 不祥的预感 Démo"), folders: [written])
        let decomposed = scratch.appending(path: "D/SteamLibrary/SteamApps/common/sense 不祥的预感 De\u{301}mo/bin").path
        XCTAssertTrue(SessionWatch.isGameProcess(process(1, ["Sense.exe"], cwd: decomposed), rule: sense))
        XCTAssertTrue(SessionWatch.isGameProcess(process(1, ["SENSE.EXE"], cwd: decomposed), rule: sense), "the name in another case than on disk")
        XCTAssertTrue(SessionWatch.isGameProcess(process(1, ["Z:\\Volumes\\D\\SteamLibrary\\steamapps\\common\\Sense 不祥的预感 De\u{301}mo\\Sense.exe"], cwd: nil), rule: sense))
        let reblade = GameProcessRule(markers: SessionWatch.markers(installdir: "ReBlade 蝼蚁之城 Demo"),
                                      folders: [try files(["ReBlade.exe"], in: "x/steamapps/common/ReBlade 蝼蚁之城 Demo")])
        XCTAssertTrue(SessionWatch.isGameProcess(process(1, ["ReBlade.exe"], cwd: reblade.folders[0]), rule: reblade))
    }

    func testALearnedNameCountsOutsideOtherGamesFolders() {
        let names: Set<String> = ["synergia.exe"]
        XCTAssertTrue(SessionWatch.isGameProcess(process(1, ["Synergia.exe", "-restart"], cwd: "/b/drive_c/users/steamuser"), rule: rule, names: names))
        XCTAssertTrue(SessionWatch.isGameProcess(process(1, ["Synergia.exe"], cwd: nil), rule: rule, names: names))
        XCTAssertFalse(SessionWatch.isGameProcess(process(1, ["Synergia.exe"], cwd: "/Volumes/MEDIA_DEV/roms/steam/steamapps/common/Synergia"), rule: rule, names: names),
                       "the full game's folder is another game's")
        XCTAssertFalse(SessionWatch.isGameProcess(process(1, ["MySynergia.exe"], cwd: nil), rule: rule, names: names))
        XCTAssertFalse(SessionWatch.isGameProcess(process(1, ["Synergia.exe"], cwd: nil), rule: rule), "no name learned, no folder, no marker")
    }

    func testAFolderOnlyMatchTeachesNoName() {
        XCTAssertTrue(SessionWatch.programNames(rule, among: [process(1, ["Synergia.exe"], cwd: folder)]).isEmpty)
        XCTAssertTrue(SessionWatch.programNames(rule, among: [process(1, [#"C:\windows\system32\start.exe"#, "/d", #"Z:\Volumes\MEDIA_DEV\roms\steam\steamapps\common\Synergia Demo\data"#], cwd: nil)]).isEmpty,
                      "a marker in an argument names no program of the game")
    }

    func testExcludedProcessesNeverCount() throws {
        let common = try files(["Diablo IV.exe", "Diablo IV Launcher.exe"], in: "b/drive_c/Program Files (x86)/Diablo IV")
        let bnet = GameProcessRule(markers: ["Diablo IV\\"], excluding: ["Launcher.exe"], folders: [common])
        XCTAssertFalse(SessionWatch.isGameProcess(process(1, [#"C:\Program Files (x86)\Diablo IV\Diablo IV Launcher.exe"#, "--productcode=fenris"], cwd: common), rule: bnet))
        XCTAssertFalse(SessionWatch.isGameProcess(process(1, ["Diablo IV Launcher.exe"], cwd: common), rule: bnet))
        XCTAssertTrue(SessionWatch.isGameProcess(process(1, ["Diablo IV.exe"], cwd: common), rule: bnet))
    }

    /// With no process facts the answer is the ps answer, as before.
    func testWithoutFactsTheAnswerIsThePsAnswer() {
        let civ = GameSession(title: "Civilization IV", bottleName: "Games", appid: 3900,
                              markers: SessionWatch.markers(installdir: "Sid Meier's Civilization IV Beyond the Sword"))
        let first = #"""
            70002   ??  S      0:09.00 C:\Program Files (x86)\Steam\steamapps\common\Sid Meier's Civilization IV Beyond the Sword\Beyond the Sword\Civ4BeyondSword.exe
            """#
        let relaunched = "70009   ??  S      0:42.00 Civ4BeyondSword.exe -tutorial"
        let names = SessionWatch.programNames(civ, ps: first)
        for (ps, known) in [(first, Set<String>()), (relaunched, Set<String>()), (relaunched, names), (steamOnly, names)] {
            XCTAssertEqual(SessionWatch.isRunning(civ, names: known, ps: ps, processes: []), SessionWatch.isAlive(civ, names: known, ps: ps), ps)
        }
        XCTAssertTrue(SessionWatch.isRunning(civ, names: names, ps: relaunched, processes: []))
        XCTAssertFalse(SessionWatch.isRunning(civ, names: [], ps: relaunched, processes: []))
    }

    func testFoldersAreTheInstallFolderAndWhereItLinksTo() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "hb-folders-\(UUID().uuidString)")
        let real = root.appending(path: "disk/steamapps/common/G"), link = root.appending(path: "library")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root.appending(path: "disk"))
        defer { try? FileManager.default.removeItem(at: root) }
        let written = link.appending(path: "steamapps/common/G").path
        let folders = SessionWatch.folders(link.appending(path: "steamapps/common/G"))
        XCTAssertEqual(folders.count, 2, "\(folders)")
        XCTAssertEqual(folders.first, written)
        XCTAssertTrue(folders.last?.hasSuffix("/disk/steamapps/common/G") == true && folders.last?.hasPrefix("/private/") == true,
                      "the form the kernel reports a working directory in: \(folders)")
        XCTAssertEqual(SessionWatch.folders(nil), [])
        XCTAssertEqual(SessionWatch.folders(root.appending(path: "missing")), [root.appending(path: "missing").path])
    }

    func testCommonRedistInstallersStartedByARelativePathDoNotCount() {
        XCTAssertFalse(SessionWatch.isGameProcess(process(1, ["DXSETUP.exe", "/silent"], cwd: folder + "/_CommonRedist/DirectX/Jun2010"), rule: rule))
        XCTAssertFalse(SessionWatch.isGameProcess(process(1, ["vc_redist.x64.exe", "/q"], cwd: folder + "/_CommonRedist/vcredist/2019"), rule: rule))
    }

    // MARK: Following a game (GameWatch): what a launch's wait, its session and highball verify use

    func testASessionKnowsTheFolderItsWaitWatched() {
        let waited = GameProcessRule(markers: SessionWatch.markers(installdir: "Synergia Demo"), excluding: ["Launcher.exe"], folders: [folder])
        let session = GameSession(title: "Synergia Demo", bottleName: "Games", appid: 1108830, rule: waited, renderer: "dxmt")
        XCTAssertEqual(session.rule, waited)
        XCTAssertEqual(session.renderer, "dxmt")
        let prefix = URL(fileURLWithPath: "/b")
        XCTAssertEqual(GameWatch(session, prefix: prefix).rule, waited)
        XCTAssertEqual(GameWatch(session, prefix: prefix).prefix, prefix)
        let byName = GameSession(title: "Pin", bottleName: "Games", appid: nil, markers: ["pin.exe"])
        XCTAssertNil(GameWatch(byName, prefix: prefix).prefix, "no folder, so only ps is read")
    }

    /// The session keeps its game through the launcher's exit and a bare relaunch, and ends once
    /// only Steam and a store client the game opened are left.
    func testAWatchFollowsTheGameThroughItsLauncherAndARelaunch() {
        let session = GameSession(title: "Synergia Demo", bottleName: "Games", appid: 1108830, rule: rule)
        var watch = GameWatch(session, prefix: URL(fileURLWithPath: "/b"))
        let launcherChild = process(70002, [#"Z:\\Volumes\\MEDIA_DEV\\roms\\steam\\steamapps\\common\\Synergia Demo\\lib\\windows-i686\\Synergia.exe"#], cwd: folder)
        XCTAssertTrue(watch.runs(in: SessionWatch.Sighting(ps: doubled, processes: [launcherChild])), "the wait ends")
        watch.learn(from: SessionWatch.Sighting(ps: doubled, processes: [launcherChild]))
        XCTAssertEqual(watch.names, ["synergia.exe"])
        let relaunched = process(70003, ["Synergia.exe"], cwd: folder)
        XCTAssertTrue(watch.sees(SessionWatch.Sighting(ps: steamOnly, processes: [relaunched])))
        XCTAssertTrue(watch.sees(SessionWatch.Sighting(ps: steamClient + "\n70004 ?? S 0:01.00 Synergia.exe", processes: [])),
                      "a learned name in ps alone")
        let client = process(70005, [#"C:\Program Files (x86)\Ubisoft\Ubisoft Game Launcher\upc.exe"#], cwd: folder)
        let shell = process(70006, ["-zsh"], cwd: folder, wine: false)
        XCTAssertFalse(watch.sees(SessionWatch.Sighting(ps: steamClient, processes: [client, shell])))
    }

    // MARK: Real processes

    /// A test environment, a game folder in it that no other process on the Mac names, and an
    /// environment beside it.
    private struct TestEnvironment {
        let base: URL, prefix: URL, other: URL, game: URL, installdir: String
        init() throws {
            base = FileManager.default.temporaryDirectory.appending(path: "hb-facts-\(UUID().uuidString)")
            prefix = base.appending(path: "Games"); other = base.appending(path: "Other")
            installdir = "G \(UUID().uuidString.prefix(8))"
            game = prefix.appending(path: "drive_c/Program Files (x86)/Steam/steamapps/common/\(installdir)")
            for d in [game, other.appending(path: "drive_c"), base.appending(path: "bin")] {
                try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
            }
            try Data("MZ".utf8).write(to: game.appending(path: "G.exe"))   // what rule 4 looks for
        }
        var session: GameSession {
            GameSession(title: "G", bottleName: "Games", appid: 1,
                        rule: GameProcessRule(markers: SessionWatch.markers(installdir: installdir), folders: SessionWatch.folders(game)))
        }
    }

    /// A copy of /bin/sleep signed for this Mac alone. Apple's own programs hide their environment
    /// from other processes (measured 2026-12-26: /bin/sleep started with WINEPREFIX showed none),
    /// and Wine's programs are not Apple's, so this stands in for a Wine process with a readable
    /// WINEPREFIX.
    private func sleeper(in dir: URL) throws -> URL {
        let copy = dir.appending(path: "sleeper")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/sleep"), to: copy)
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", copy.path]
        sign.standardOutput = FileHandle.nullDevice
        sign.standardError = FileHandle.nullDevice
        try sign.run()
        sign.waitUntilExit()
        guard sign.terminationStatus == 0 else { throw XCTSkip("codesign could not sign a copy of /bin/sleep") }
        return copy
    }

    /// Starts `program` with `arguments` as its whole command line, as Wine starts a program it was
    /// given by a relative path: the first word is whatever the caller wrote.
    private func start(_ program: URL, _ arguments: [String], in cwd: URL, environment: [String]) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addchdir_np(&actions, cwd.path)
        let argv = arguments.map { strdup($0) } + [nil], envp = environment.map { strdup($0) } + [nil]
        defer { (argv + envp).forEach { free($0) } }
        var pid: pid_t = 0
        let status = posix_spawn(&pid, program.path, &actions, nil, argv, envp)
        guard status == 0 else { throw XCTSkip("posix_spawn failed: \(String(cString: strerror(status)))") }
        usleep(300_000)
        var code: Int32 = 0
        guard waitpid(pid, &code, WNOHANG) == 0 else { throw XCTSkip("\(program.lastPathComponent) did not keep running") }
        return pid
    }

    private func end(_ pid: pid_t) {
        kill(pid, SIGTERM)
        var code: Int32 = 0
        waitpid(pid, &code, 0)
    }

    /// A Wine-shaped process started by its bare file name in the game's folder is the game, in
    /// its own environment only. One named by a full path elsewhere is not.
    func testARealProcessIsFoundByItsFolderInItsOwnEnvironmentOnly() throws {
        let env = try TestEnvironment()
        defer { try? FileManager.default.removeItem(at: env.base) }
        let sleeper = try sleeper(in: env.base.appending(path: "bin"))
        let game = try start(sleeper, ["G.exe", "10"], in: env.game, environment: ["WINEPREFIX=\(env.prefix.path)"])
        defer { end(game) }
        let client = try start(sleeper, [#"C:\Program Files (x86)\Ubisoft\Ubisoft Game Launcher\upc.exe"#, "10"], in: env.game,
                               environment: ["WINEPREFIX=\(env.prefix.path)"])
        defer { end(client) }

        let session = env.session
        let facts = ProcessTable.facts(ofPrefix: env.prefix)
        XCTAssertEqual(facts.first { $0.pid == game }?.arguments, ["G.exe", "10"], "\(facts)")
        XCTAssertEqual(facts.first { $0.pid == game }?.isWine, true, "its WINEPREFIX is readable")
        XCTAssertEqual(SessionWatch.gamePIDs(session.rule, among: facts), [game])
        XCTAssertEqual(SessionWatch.pids(ofPrefix: env.prefix, session: session), [game], "Stop ends the game, not the client")
        let watch = GameWatch(session, prefix: env.prefix)
        let seen = watch.look()
        XCTAssertFalse(SessionWatch.isAlive(session, names: [], ps: seen.ps), "its command line has no folder")
        XCTAssertTrue(watch.runs(in: seen))
        XCTAssertFalse(GameWatch(rule: GameProcessRule(markers: session.markers), prefix: env.prefix).runs(in: seen),
                       "without the folder only the command line counts")
        XCTAssertFalse(ProcessTable.facts(ofPrefix: env.other).contains { $0.pid == game }, "another environment")
        XCTAssertTrue(SessionWatch.pids(ofPrefix: env.other, session: session).isEmpty)
        XCTAssertEqual(ProcessTable.processes(ofPrefix: env.prefix).sorted(), facts.map(\.pid).sorted(), "the same members as before")
    }

    /// A Terminal shell in the game's folder, or any program of the Mac's with no WINEPREFIX, is
    /// in the environment by its folder alone (ProcessTable.belongs) and never the game.
    func testARealShellInTheGamesFolderIsNotTheGame() throws {
        let env = try TestEnvironment()
        defer { try? FileManager.default.removeItem(at: env.base) }
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", "sleep 10; true", "G.exe"]   // a lone command would be exec'd, and the shell's line is the point
        shell.currentDirectoryURL = env.game
        try shell.run()
        defer { shell.terminate(); shell.waitUntilExit() }
        let bare = try start(try sleeper(in: env.base.appending(path: "bin")), ["G.exe", "10"], in: env.game, environment: ["LANG=C"])
        defer { end(bare) }

        let session = env.session
        let facts = ProcessTable.facts(ofPrefix: env.prefix)
        for pid in [shell.processIdentifier, bare] {
            XCTAssertEqual(facts.first { $0.pid == pid }?.isWine, false, "in the environment by its folder only: \(facts)")
        }
        XCTAssertTrue(SessionWatch.gamePIDs(session.rule, among: facts).isEmpty, "\(facts)")
        XCTAssertTrue(SessionWatch.pids(ofPrefix: env.prefix, session: session).isEmpty, "Stop leaves them alone")
        let watch = GameWatch(session, prefix: env.prefix)
        XCTAssertFalse(watch.runs(in: watch.look()))
    }

    /// The Discord bridge takes the game's environment from what the session watch sees: a line
    /// that carries the folder, as main's raw markers read it, one with doubled separators, which
    /// they missed, and a game found by the folder it works in, whose line names no folder.
    func testTheDiscordBridgeFindsTheGameTheWatchSees() throws {
        let env = try TestEnvironment()
        defer { try? FileManager.default.removeItem(at: env.base) }
        let sleeper = try sleeper(in: env.base.appending(path: "bin"))
        let wine = ["WINEPREFIX=\(env.prefix.path)", "WINEMSYNC=1"]
        let byMarkers = GameSession(title: "G", bottleName: "Games", appid: 1, markers: SessionWatch.markers(installdir: env.installdir))
        for (program, raw) in [(#"C:\b\steamapps\common\"# + env.installdir + #"\G.exe"#, true),
                               (#"Z:\\b\\steamapps\\common\\"# + env.installdir + #"\\G.exe"#, false)] {
            let game = try start(sleeper, [program, "10"], in: env.base, environment: wine)
            let ps = SessionWatch.currentProcessList()
            XCTAssertEqual(byMarkers.markers.contains { ps.contains($0) }, raw, program)
            XCTAssertEqual(DiscordSessions.environment(for: byMarkers, prefix: env.prefix, processList: ps)?["WINEMSYNC"], "1", program)
            XCTAssertNil(DiscordSessions.environment(for: byMarkers, prefix: env.other, processList: ps), "another environment: \(program)")
            end(game)
        }

        let bare = try start(sleeper, ["G.exe", "10"], in: env.game, environment: wine)
        defer { end(bare) }
        let session = env.session
        let seen = GameWatch(session, prefix: env.prefix).look()
        XCTAssertNil(DiscordSessions.environment(for: session, prefix: env.prefix, processList: seen.ps), "its line names no folder")
        XCTAssertEqual(DiscordSessions.environment(for: session, prefix: env.prefix, seen: seen)?["WINEPREFIX"], env.prefix.path)
        XCTAssertNil(DiscordSessions.environment(for: session, prefix: env.other, seen: seen))
    }
}
