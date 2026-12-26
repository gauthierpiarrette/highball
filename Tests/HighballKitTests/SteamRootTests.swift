import XCTest
@testable import HighballKit

/// Steam's installer puts Steam in C:\Program Files\Steam instead of C:\Program Files (x86)\Steam
/// when the environment's 32-bit ProgramFilesDir is missing or an earlier install recorded that
/// folder, and Highball looked in (x86) alone: Install Steam came back, Open Steam failed and the
/// library was empty (highball#695). The 64-bit folder is a fallback only: with a steam.exe in
/// (x86), everything reads as it did.
final class SteamRootTests: XCTestCase {
    private var tmp: URL!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appending(path: "hb-steamroot-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: tmp) }

    /// The smallest file that walks like a PE: an MZ header whose e_lfanew (0x3c) points at "PE\0\0".
    private func minimalPE() -> Data {
        var b = [UInt8](repeating: 0, count: 0x100)
        b[0] = 0x4D; b[1] = 0x5A
        b[0x3c] = 0x80
        b[0x80] = 0x50; b[0x81] = 0x45
        return Data(b)
    }

    private func write(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    private func manifest(_ appid: Int, _ name: String, dir: String) -> Data {
        Data("\"AppState\"\n{\n\t\"appid\"\t\t\"\(appid)\"\n\t\"name\"\t\t\"\(name)\"\n\t\"StateFlags\"\t\t\"4\"\n\t\"installdir\"\t\t\"\(dir)\"\n}\n".utf8)
    }

    private enum Copy { case none, whole, truncated }

    /// An environment with a steam.exe in each folder as asked.
    private func environment(x86: Copy, x64: Copy) throws -> (bottle: Bottle, driveC: URL, x86: URL, x64: URL) {
        let url = tmp.appending(path: "bottle-\(UUID().uuidString)", directoryHint: .isDirectory)
        let bottle = Bottle(url: url, settings: BottleSettings(name: "b", engineID: "e"))
        let x86Root = bottle.driveC.appending(path: "Program Files (x86)/Steam")
        let x64Root = bottle.driveC.appending(path: "Program Files/Steam")
        try FileManager.default.createDirectory(at: bottle.driveC, withIntermediateDirectories: true)
        for (root, copy) in [(x86Root, x86), (x64Root, x64)] {
            switch copy {
            case .none: break
            case .whole: try write(minimalPE(), to: root.appending(path: "steam.exe"))
            case .truncated: try write(minimalPE().prefix(0x40), to: root.appending(path: "steam.exe"))
            }
        }
        return (bottle, bottle.driveC, x86Root, x64Root)
    }

    private let pinPath = "Program Files (x86)/Steam/steam.exe"

    /// What Wine is given for the Steam paths a player types or a recipe names, as before: drive_c
    /// and the path as written.
    private func assertWindowsPathsReadAsWritten(in env: (bottle: Bottle, driveC: URL, x86: URL, x64: URL),
                                                 file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(env.bottle.resolve(windowsPath: #"C:\Program Files (x86)\Steam\steam.exe"#), env.driveC.appending(path: pinPath), file: file, line: line)
        XCTAssertEqual(env.bottle.resolve(windowsPath: #"c:\program files (x86)\steam\steam.exe"#),
                       env.driveC.appending(path: "program files (x86)/steam/steam.exe"), file: file, line: line)
        XCTAssertEqual(SteamLibrary.resolve(windowsPath: #"C:\Program Files (x86)\Steam"#, driveC: env.driveC), #"C:\Program Files (x86)\Steam"#,
                       "the Steam recipe's NSIS folder", file: file, line: line)
    }

    func testSteamInProgramFilesX86ReadsAsBefore() throws {
        let env = try environment(x86: .whole, x64: .none)
        XCTAssertEqual(SteamLibrary.steamRoot(of: env.bottle), env.x86)
        XCTAssertFalse(SteamLibrary.isInProgramFiles(env.bottle))
        XCTAssertEqual(SteamLibrary.steamExecutable(of: env.bottle), env.driveC.appending(path: pinPath))
        XCTAssertTrue(SteamLibrary.isInstalled(in: env.bottle))
        XCTAssertEqual(SteamLibrary.resolve(pinPath, driveC: env.driveC), env.driveC.appending(path: pinPath))
        XCTAssertEqual(Pin(name: "Steam", path: pinPath).launchURL(driveC: env.driveC), env.driveC.appending(path: pinPath))
        assertWindowsPathsReadAsWritten(in: env)
    }

    func testSteamInProgramFilesIsFound() throws {
        let env = try environment(x86: .none, x64: .whole)
        XCTAssertEqual(SteamLibrary.steamRoot(of: env.bottle), env.x64)
        XCTAssertTrue(SteamLibrary.isInProgramFiles(env.bottle))
        XCTAssertEqual(SteamLibrary.steamFolder(of: env.bottle), env.x64)
        XCTAssertEqual(SteamLibrary.steamExecutable(of: env.bottle).path, env.x64.appending(path: "steam.exe").path)
        XCTAssertTrue(SteamLibrary.isInstalled(in: env.bottle), "the row says Open Steam, not Install Steam")
        // The Steam recipe's pin and the paths given to Wine follow it.
        let pin = Pin(name: "Steam", path: pinPath)
        XCTAssertEqual(pin.launchURL(driveC: env.driveC).path, env.x64.appending(path: "steam.exe").path)
        XCTAssertEqual(pin.executableURL(driveC: env.driveC).path, env.x64.appending(path: "steam.exe").path)
        XCTAssertEqual(env.bottle.resolve(windowsPath: #"C:\Program Files (x86)\Steam\steam.exe"#).path, env.x64.appending(path: "steam.exe").path)
        XCTAssertEqual(SteamLibrary.resolve(windowsPath: #"C:\Program Files (x86)\Steam\steam.exe"#, driveC: env.driveC), #"C:\Program Files\Steam\steam.exe"#)
        XCTAssertEqual(SteamLibrary.resolve(windowsPath: #"c:\program files (x86)\steam"#, driveC: env.driveC), #"C:\Program Files\Steam"#, "Windows paths ignore case")
        XCTAssertEqual(SteamLibrary.resolve("program files (x86)/steam/bin/cef", driveC: env.driveC).path, env.x64.appending(path: "bin/cef").path)
    }

    func testTheLibraryOfASteamInProgramFilesIsRead() throws {
        let env = try environment(x86: .none, x64: .whole)
        try write(manifest(620, "Portal 2", dir: "Portal 2"), to: env.x64.appending(path: "steamapps/appmanifest_620.acf"))
        XCTAssertEqual(SteamLibrary.games(in: env.bottle).map(\.appid), [620], "the library was empty (highball#695)")
        XCTAssertEqual(SteamLibrary.steamappsDirectories(of: env.bottle).map(\.lastPathComponent), ["steamapps"])
        XCTAssertEqual(SteamLibrary.games(in: env.bottle).first?.installFolder?.standardizedFileURL.path,
                       env.x64.appending(path: "steamapps/common/Portal 2").standardizedFileURL.path)
    }

    func testProgramFilesX86WinsWhenBothHaveSteam() throws {
        let env = try environment(x86: .whole, x64: .whole)
        XCTAssertEqual(SteamLibrary.steamRoot(of: env.bottle), env.x86)
        XCTAssertFalse(SteamLibrary.isInProgramFiles(env.bottle))
        assertWindowsPathsReadAsWritten(in: env)
        XCTAssertEqual(SteamLibrary.steamExecutable(of: env.bottle), env.driveC.appending(path: pinPath))
        XCTAssertTrue(SteamLibrary.isInstalled(in: env.bottle))
        XCTAssertEqual(SteamLibrary.resolve(pinPath, driveC: env.driveC), env.driveC.appending(path: pinPath))
        XCTAssertEqual(SteamLibrary.resolve("Program Files (x86)/Steam/steamapps/common/X/x.exe", driveC: env.driveC),
                       env.driveC.appending(path: "Program Files (x86)/Steam/steamapps/common/X/x.exe"), "nothing moves while (x86) has Steam")
        XCTAssertEqual(SteamLibrary.resolve(windowsPath: #"C:\Program Files (x86)\Steam\steam.exe"#, driveC: env.driveC), #"C:\Program Files (x86)\Steam\steam.exe"#)
    }

    func testWithoutSteamTheInstallTargetIsProgramFilesX86() throws {
        let env = try environment(x86: .none, x64: .none)
        XCTAssertNil(SteamLibrary.steamRoot(of: env.bottle))
        XCTAssertFalse(SteamLibrary.isInProgramFiles(env.bottle))
        assertWindowsPathsReadAsWritten(in: env)
        XCTAssertEqual(SteamLibrary.steamFolder(of: env.bottle).path, env.x86.path)
        XCTAssertEqual(SteamLibrary.steamExecutable(of: env.bottle).path, env.driveC.appending(path: pinPath).path)
        XCTAssertFalse(SteamLibrary.isInstalled(in: env.bottle))
        XCTAssertEqual(SteamLibrary.resolve(pinPath, driveC: env.driveC), env.driveC.appending(path: pinPath))
        XCTAssertEqual(SteamLibrary.games(in: env.bottle).count, 0)
    }

    /// A steam.exe cut short in (x86) beside a whole one in Program Files: (x86) is still the
    /// root, so the library keeps reading from it, and the row offers the installer, which writes
    /// (x86) again (highball#245 and highball#695).
    func testATruncatedSteamInProgramFilesX86StillDecides() throws {
        let env = try environment(x86: .truncated, x64: .whole)
        XCTAssertEqual(SteamLibrary.steamRoot(of: env.bottle), env.x86)
        XCTAssertEqual(SteamLibrary.steamExecutable(of: env.bottle), env.driveC.appending(path: pinPath))
        XCTAssertFalse(SteamLibrary.isInstalled(in: env.bottle), "Install Steam, not Open Steam on a file that is not a program")
        XCTAssertFalse(SteamLibrary.isInProgramFiles(env.bottle))
        XCTAssertEqual(Pin(name: "Steam", path: pinPath).launchURL(driveC: env.driveC), env.driveC.appending(path: pinPath))
        // The installer the row offers writes (x86) again.
        assertWindowsPathsReadAsWritten(in: env)
    }

    /// A steam.exe cut short in Program Files with nothing in (x86): the library keeps reading
    /// Program Files, the row offers the installer, and the Steam recipe's NSIS folder names
    /// Program Files\Steam, so the installer writes a whole client over the one there and its games
    /// stay. Aimed at (x86), it put an empty client in front of them (highball#245, highball#695).
    func testATruncatedSteamInProgramFilesIsRepairedInPlace() throws {
        let env = try environment(x86: .none, x64: .truncated)
        try write(manifest(620, "Portal 2", dir: "Portal 2"), to: env.x64.appending(path: "steamapps/appmanifest_620.acf"))
        XCTAssertEqual(SteamLibrary.steamRoot(of: env.bottle), env.x64)
        XCTAssertTrue(SteamLibrary.isInProgramFiles(env.bottle))
        XCTAssertEqual(SteamLibrary.steamExecutable(of: env.bottle).path, env.x64.appending(path: "steam.exe").path)
        XCTAssertFalse(SteamLibrary.isInstalled(in: env.bottle), "Install Steam, not Open Steam on a file that is not a program")
        XCTAssertEqual(SteamLibrary.games(in: env.bottle).map(\.appid), [620], "the library stays")
        guard case let .registry(_, _, _, data) = try steamRecipe().steps.first(where: { if case .registry = $0 { return true } else { return false } })
        else { return XCTFail("registry step") }
        XCTAssertEqual(SteamLibrary.resolve(windowsPath: data, driveC: env.driveC), #"C:\Program Files\Steam"#, "what RecipeRunner writes")
    }

    /// A Program Files (x86)\Steam folder with no steam.exe in it beside the Steam in Program Files (a fix 0.10.32 applied
    /// leaves steamapps/common/<game> there): the Steam recipe's NSIS folder still names Program Files\Steam, so the
    /// installer repairs the Steam that holds the games. At 3849c98 the folder being there kept the value at (x86), and
    /// the installer would have put an empty client in front of them (the review of 0.10.33).
    func testTheNSISFolderFollowsSteamPastAnEmptyX86Folder() throws {
        let env = try environment(x86: .none, x64: .truncated)
        try FileManager.default.createDirectory(at: env.x86.appending(path: "steamapps/common/Game"), withIntermediateDirectories: true)
        XCTAssertEqual(SteamLibrary.steamRoot(of: env.bottle), env.x64)
        guard case let .registry(_, _, _, data) = try steamRecipe().steps.first(where: { if case .registry = $0 { return true } else { return false } })
        else { return XCTFail("registry step") }
        XCTAssertEqual(SteamLibrary.resolve(windowsPath: data, driveC: env.driveC), #"C:\Program Files\Steam"#, "what RecipeRunner writes")
        XCTAssertEqual(SteamLibrary.resolve(windowsPath: data + "\\", driveC: env.driveC), #"C:\Program Files\Steam\"#)
        XCTAssertEqual(SteamLibrary.resolve("Program Files (x86)/Steam", driveC: env.driveC).path, env.x64.path)
        // A path under Steam keeps its rule: what is there is read where it is, what is not follows Steam.
        XCTAssertEqual(SteamLibrary.resolve("Program Files (x86)/Steam/steamapps/common/Game", driveC: env.driveC),
                       env.driveC.appending(path: "Program Files (x86)/Steam/steamapps/common/Game"))
        XCTAssertEqual(SteamLibrary.resolve("Program Files (x86)/Steam/steamapps/common/Other", driveC: env.driveC).path,
                       env.x64.appending(path: "steamapps/common/Other").path)
        // With Steam in (x86), or none, the folder is the step's own.
        for other in [try environment(x86: .whole, x64: .whole), try environment(x86: .truncated, x64: .whole), try environment(x86: .none, x64: .none)] {
            XCTAssertEqual(SteamLibrary.resolve(windowsPath: data, driveC: other.driveC), data)
        }
    }

    /// `highball bottle ps --expect` judges a program against the pin whose folder it runs from:
    /// the Steam pin's, with sync off, for Steam's own processes in Program Files\Steam.
    func testSteamsProgramsInProgramFilesBelongToItsPin() throws {
        let steam = Pin(name: "Steam", path: pinPath, environment: ["WINEMSYNC": "0", "WINEESYNC": "0"])
        let rockstar = Pin(name: "Rockstar Launcher", path: "Program Files/Rockstar Games/Launcher/Launcher.exe")
        let helper = #"C:\Program Files\Steam\bin\cef\cef.win7x64\steamwebhelper.exe"#
        let x64 = try environment(x86: .none, x64: .whole)
        XCTAssertEqual(Bottle.pin(owning: helper, in: [steam, rockstar], driveC: x64.driveC)?.name, "Steam")
        XCTAssertEqual(Bottle.pin(owning: #"C:\Program Files\Steam\steam.exe"#, in: [steam, rockstar], driveC: x64.driveC)?.environment["WINEMSYNC"], "0")
        XCTAssertEqual(Bottle.pin(owning: #"C:\Program Files\Rockstar Games\Launcher\Launcher.exe"#, in: [steam, rockstar], driveC: x64.driveC)?.name, "Rockstar Launcher")
        XCTAssertNil(Bottle.pin(owning: helper, in: [steam, rockstar]), "by its path alone, as before")
        // A pin added by hand in Program Files\Steam is stored there and has a longer path than steam.exe's: Steam's own
        // pin still owns steam.exe, whichever comes first (the #989 end-to-end check, 2026-12-26).
        let uninstall = Pin(name: "Steam uninstaller", path: "Program Files/Steam/uninstall.exe")
        for pins in [[steam, uninstall], [uninstall, steam]] {
            XCTAssertEqual(Bottle.pin(owning: #"C:\Program Files\Steam\steam.exe"#, in: pins, driveC: x64.driveC)?.name, "Steam")
            XCTAssertEqual(Bottle.pin(owning: #"C:\Program Files\Steam\uninstall.exe"#, in: pins, driveC: x64.driveC)?.name, "Steam uninstaller")
            XCTAssertEqual(Set(Bottle.pins(owning: helper, in: pins, driveC: x64.driveC).map(\.name)), ["Steam", "Steam uninstaller"],
                           "steamwebhelper.exe is judged against both, so the Steam pin's sync off counts")
        }
        // With Steam in (x86) its pin owns the (x86) programs and nothing in Program Files, as before.
        let both = try environment(x86: .whole, x64: .whole)
        XCTAssertEqual(Bottle.pin(owning: #"C:\Program Files (x86)\Steam\bin\cef\cef.win7x64\steamwebhelper.exe"#, in: [steam, rockstar], driveC: both.driveC)?.name, "Steam")
        XCTAssertNil(Bottle.pin(owning: helper, in: [steam, rockstar], driveC: both.driveC))
    }

    func testOnlyPathsUnderSteamThatAreNotThereMove() throws {
        let env = try environment(x86: .none, x64: .whole)
        for path in ["windows/system32/notepad.exe", "Program Files (x86)/SteamLibrary/x.exe",
                     "Program Files (x86)/Steam/../Other/x.exe", "Program Files (x86)/Steam/steamapps/../../x"] {
            XCTAssertEqual(SteamLibrary.resolve(path, driveC: env.driveC), env.driveC.appending(path: path), path)
        }
        // A file left in an (x86) Steam folder without its steam.exe is read where it is.
        let left = "Program Files (x86)/Steam/steamapps/common/Old/old.exe"
        try write(Data(), to: env.driveC.appending(path: left))
        XCTAssertEqual(SteamLibrary.resolve(left, driveC: env.driveC), env.driveC.appending(path: left))
        XCTAssertEqual(SteamLibrary.resolve(windowsPath: #"C:\Program Files (x86)\Steam\..\x"#, driveC: env.driveC), #"C:\Program Files (x86)\Steam\..\x"#)
        XCTAssertEqual(SteamLibrary.resolve(windowsPath: #"D:\Program Files (x86)\Steam\steam.exe"#, driveC: env.driveC), #"D:\Program Files (x86)\Steam\steam.exe"#)
    }

    // MARK: The Steam recipe

    /// highball-db's recipes/launchers/steam.json as shipped (its notes shortened): no installed
    /// markers, so `missingLauncherPrograms` is the check that decides.
    private func steamRecipe() throws -> Recipe {
        try JSONDecoder().decode(Recipe.self, from: Data(#"""
        {"id": "steam", "kind": "launcher", "title": "Steam", "renderer": "dxmt", "steps": [
          {"type": "note", "text": "Steam's own CEF interface hangs under msync/esync."},
          {"type": "sync", "sync": "msync"},
          {"type": "registry", "key": "HKLM\\Software\\Wow6432Node\\Valve\\Steam\\NSIS", "name": "Path", "valueType": "REG_SZ", "data": "C:\\Program Files (x86)\\Steam"},
          {"type": "installer", "url": "https://cdn.akamai.steamstatic.com/client/installer/SteamSetup.exe", "sha256": null, "arguments": ["/S"], "label": "SteamSetup", "slow": "Steam's first launch takes 15 to 25 minutes."},
          {"type": "pin", "pin": {"id": "0B5B2C6E-7B1E-4B9E-9C6E-5A1F3D2E1C01", "name": "Steam", "path": "Program Files (x86)/Steam/steam.exe", "arguments": [], "environment": {"WINEMSYNC": "0", "WINEESYNC": "0"}}},
          {"type": "note", "text": "First launch downloads the 64-bit client."},
          {"type": "note", "text": "Leave GPU accelerated rendering in web views on."}]}
        """#.utf8))
    }

    /// The Steam recipe's install check and its pin agree with the resolver: the install ended with
    /// "Steam wasn't installed" for a Steam in Program Files (highball#695).
    func testTheSteamRecipeCountsASteamInProgramFiles() throws {
        let recipe = try steamRecipe()
        XCTAssertNil(recipe.installedMarkers)
        let none = try environment(x86: .none, x64: .none)
        XCTAssertEqual(recipe.missingLauncherPrograms(driveC: none.driveC), ["steam.exe"])

        let x64 = try environment(x86: .none, x64: .whole)
        XCTAssertEqual(recipe.missingLauncherPrograms(driveC: x64.driveC), [], "the installer did put Steam in the environment")

        let x86 = try environment(x86: .whole, x64: .none)
        XCTAssertEqual(recipe.missingLauncherPrograms(driveC: x86.driveC), [])
        // A new install aims at (x86): with no Steam there, the NSIS folder RecipeRunner writes is the step's own.
        guard case let .registry(_, _, _, data) = recipe.steps[2] else { return XCTFail("registry step") }
        XCTAssertEqual(data, #"C:\Program Files (x86)\Steam"#)
        XCTAssertEqual(SteamLibrary.resolve(windowsPath: data, driveC: none.driveC), data)
        XCTAssertEqual(SteamLibrary.resolve(windowsPath: data, driveC: x86.driveC), data)
    }

    /// A launcher recipe's file marker under Program Files (x86)\Steam is looked for where the
    /// environment's Steam is. No shipped recipe has one today.
    func testAFileMarkerUnderSteamFollowsSteam() throws {
        let recipe = try JSONDecoder().decode(Recipe.self, from: Data(#"""
        {"id": "a-launcher", "kind": "launcher", "title": "A launcher", "steps": [],
         "installedMarkers": [{"file": "Program Files (x86)/Steam/steam.exe"}]}
        """#.utf8))
        XCTAssertFalse(recipe.isInstalled(in: try environment(x86: .none, x64: .none).bottle))
        XCTAssertTrue(recipe.isInstalled(in: try environment(x86: .none, x64: .whole).bottle))
        XCTAssertTrue(recipe.isInstalled(in: try environment(x86: .whole, x64: .none).bottle))
    }

    /// A Steam in Program Files with a second library on D:, both listed in its libraryfolders.vdf
    /// as Steam writes them: a game on D: gets its fix there, and a game in Steam's own library gets
    /// it under Program Files\Steam, the path Steam starts it from, whatever the case of the
    /// recipe's folder name.
    func testAGamesFixInEitherLibraryOfASteamInProgramFiles() throws {
        let env = try environment(x86: .none, x64: .whole)
        let disk = tmp.appending(path: "Disk", directoryHint: .isDirectory)
        let external = disk.appending(path: "SteamLibrary", directoryHint: .isDirectory)
        let dosdevices = env.bottle.url.appending(path: "dosdevices", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dosdevices, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: dosdevices.appending(path: "c:").path, withDestinationPath: "../drive_c")
        try FileManager.default.createSymbolicLink(atPath: dosdevices.appending(path: "d:").path, withDestinationPath: disk.path)
        try write(Data("""
        "libraryfolders"
        {
        \t"0"
        \t{
        \t\t"path"\t\t"C:\\\\Program Files\\\\Steam"
        \t}
        \t"1"
        \t{
        \t\t"path"\t\t"D:\\\\SteamLibrary"
        \t}
        }
        """.utf8), to: env.x64.appending(path: "steamapps/libraryfolders.vdf"))
        try write(manifest(620, "Portal 2", dir: "Portal 2"), to: external.appending(path: "steamapps/appmanifest_620.acf"))
        try write(Data(), to: external.appending(path: "steamapps/common/Portal 2/portal2.exe"))
        try write(manifest(220, "Half-Life 2", dir: "Half-Life 2"), to: env.x64.appending(path: "steamapps/appmanifest_220.acf"))
        try write(Data(), to: env.x64.appending(path: "steamapps/common/Half-Life 2/hl2.exe"))
        let games = SteamLibrary.games(in: env.bottle)
        XCTAssertEqual(Set(games.map(\.appid)), [220, 620])

        let onD = "Program Files (x86)/Steam/steamapps/common/Portal 2/bin/d3d9.dll"
        XCTAssertEqual(Recipe.target(of: onD, driveC: env.driveC, steamGames: games).standardizedFileURL.path,
                       external.appending(path: "steamapps/common/Portal 2/bin/d3d9.dll").standardizedFileURL.path)
        XCTAssertEqual(Recipe.registryName(#"C:\Program Files (x86)\Steam\steamapps\common\Portal 2\bin\d3d9"#, bottleURL: env.bottle.url, steamGames: games),
                       #"D:\SteamLibrary\steamapps\common\Portal 2\bin\d3d9"#)

        for own in ["Program Files (x86)/Steam/steamapps/common/Half-Life 2/bin/d3d9.dll",
                    "Program Files (x86)/Steam/steamapps/common/half-life 2/bin/d3d9.dll"] {
            let dest = Recipe.target(of: own, driveC: env.driveC, steamGames: games)
            XCTAssertEqual(dest, SteamLibrary.resolve(own, driveC: env.driveC), "the step's own path, so RecipeRunner logs no other library")
            XCTAssertEqual(dest.path.lowercased(), env.x64.appending(path: "steamapps/common/half-life 2/bin/d3d9.dll").path.lowercased())
        }
        XCTAssertEqual(Recipe.registryName(#"C:\Program Files (x86)\Steam\steamapps\common\Half-Life 2\bin\d3d9"#, bottleURL: env.bottle.url, steamGames: games),
                       #"C:\Program Files\Steam\steamapps\common\Half-Life 2\bin\d3d9"#)
    }

    func testAGamesFixFollowsASteamInProgramFiles() throws {
        let env = try environment(x86: .none, x64: .whole)
        let path = "Program Files (x86)/Steam/steamapps/common/Portal 2/portal2/cfg/autoexec.cfg"
        XCTAssertEqual(Recipe.target(of: path, driveC: env.driveC, steamGames: []).path,
                       env.x64.appending(path: "steamapps/common/Portal 2/portal2/cfg/autoexec.cfg").path, "a game not installed yet")
        try write(manifest(620, "Portal 2", dir: "Portal 2"), to: env.x64.appending(path: "steamapps/appmanifest_620.acf"))
        try write(Data(), to: env.x64.appending(path: "steamapps/common/Portal 2/portal2.exe"))
        let games = SteamLibrary.games(in: env.bottle)
        XCTAssertEqual(Recipe.target(of: path, driveC: env.driveC, steamGames: games).standardizedFileURL.path,
                       env.x64.appending(path: "steamapps/common/Portal 2/portal2/cfg/autoexec.cfg").standardizedFileURL.path)

        let name = #"C:\Program Files (x86)\Steam\steamapps\common\Portal 2\bin\d3d9"#
        XCTAssertEqual(Recipe.registryName(name, bottleURL: env.bottle.url, steamGames: games),
                       #"C:\Program Files\Steam\steamapps\common\Portal 2\bin\d3d9"#, "the path Steam starts the game from")
        XCTAssertEqual(Recipe.registryName("mfplat", bottleURL: env.bottle.url, steamGames: games), "mfplat")

        let copy = try JSONDecoder().decode(Recipe.self, from: Data("""
        {"id": "portal-2", "kind": "game", "title": "Portal 2", "steps": [
          {"type": "copy", "from": "engine/lib/wine/i386-windows/d3d9.dll", "to": "Program Files (x86)/Steam/steamapps/common/Portal 2/bin/d3d9.dll", "asNative": true}]}
        """.utf8))
        XCTAssertFalse(copy.artifactsPresent(driveC: env.driveC))
        try write(Data("x".utf8), to: env.x64.appending(path: "steamapps/common/Portal 2/bin/d3d9.dll"))
        XCTAssertTrue(copy.artifactsPresent(driveC: env.driveC), "the copy is looked for where it was written")
    }
}
