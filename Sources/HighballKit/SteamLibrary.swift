import Foundation

/// A game installed by the Windows Steam client inside a bottle, read from
/// `steamapps/appmanifest_<appid>.acf`.
public struct SteamGame: Identifiable, Sendable, Hashable {
    public let appid: Int
    public let name: String
    public let installdir: String
    public let sizeOnDisk: Int64
    public let stateFlags: Int
    /// Steam's own LastPlayed from the ACF (unix seconds; 0 = never). Seeds the library's
    /// Continue shelf so it works on first run and tracks plays Steam started without us.
    public let lastPlayed: Date?
    /// The Steam library folder the game is installed in, the directory holding `steamapps`.
    /// Steam keeps more than one, the second often on an external disk, so the install path
    /// cannot be derived from the bottle alone. nil for a game built without one.
    public let libraryRoot: URL?
    /// The Steam client that installed the game, as the ACF's LauncherPath records it: a Windows
    /// path for Steam in an environment (`C:\\Program Files (x86)\\Steam\\steam.exe`), a Mac
    /// path for Steam for Mac. nil when the manifest has none.
    public let launcherPath: String?
    /// The 64-bit Steam ID of the account that installed the game (or updated it last), as the
    /// ACF's LastOwner records it; nil when it has none. Who installed it, not who owns it: two
    /// accounts on one Steam may both own a game (SteamAccounts).
    public let lastOwner: UInt64?

    public init(appid: Int, name: String, installdir: String, sizeOnDisk: Int64, stateFlags: Int, lastPlayed: Date?,
                libraryRoot: URL? = nil, launcherPath: String? = nil, lastOwner: UInt64? = nil) {
        self.appid = appid; self.name = name; self.installdir = installdir; self.sizeOnDisk = sizeOnDisk
        self.stateFlags = stateFlags; self.lastPlayed = lastPlayed; self.libraryRoot = libraryRoot
        self.launcherPath = launcherPath; self.lastOwner = lastOwner
    }

    /// Installed by a Windows Steam, the one in an environment. A library folder both clients use
    /// (an external drive, say) shows Steam for Mac the Windows client's manifests too, and a
    /// Windows-only game then read as installed in Steam for Mac and played there: Forza Horizon 6
    /// got "Play on Mac" and never its own fix (Discord, 2026-10-09).
    public var installedByWindowsSteam: Bool {
        guard let path = launcherPath else { return false }
        return path.lowercased().hasSuffix(".exe") || path.range(of: #"^[A-Za-z]:\\"#, options: .regularExpression) != nil
    }

    public var id: Int { appid }
    /// Where the game's files are, when the library folder is known.
    public var installFolder: URL? {
        guard let libraryRoot, !installdir.isEmpty else { return nil }
        return libraryRoot.appending(path: "steamapps/common/\(installdir)", directoryHint: .isDirectory)
    }
    /// Only a plain FullyInstalled record is ready for Play.
    public var isReady: Bool { stateFlags == 4 }
    /// Steam keeps FullyInstalled (4) set while updating an existing build. A first download
    /// can have the same update bits but lacks FullyInstalled.
    public var hasPendingUpdate: Bool {
        let update = 2 | 8 | 256 | 512 | 1024      // required, queued, running, paused, started
        let unavailable = 1 | 32 | 64 | 128 | 2048 // uninstalled, missing files, shared only, corrupt, uninstalling
        return stateFlags & 4 != 0 && stateFlags & update != 0 && stateFlags & unavailable == 0
    }

    /// For library membership and disk usage. Copying an install needs the stricter check below.
    public var isInstalled: Bool { isReady || hasPendingUpdate }

    /// Every file of the installed build is in its folder: fully installed, at most with an update waiting (StateFlags
    /// 6, update required). Steam stages an update's files elsewhere until it applies them, so such a folder is whole,
    /// and a Steam that finds its record updates it as it would any copy. Anything else (downloading, updating, paused,
    /// files missing) is not.
    public var isFullyInstalled: Bool { stateFlags & 4 != 0 && stateFlags & ~6 == 0 }

    /// Steam CDN artwork (no key needed).
    public var headerImage: URL { URL(string: "https://cdn.akamai.steamstatic.com/steam/apps/\(appid)/header.jpg")! }
    public var capsuleImage: URL { URL(string: "https://cdn.akamai.steamstatic.com/steam/apps/\(appid)/library_600x900.jpg")! }
}

public enum SteamLibrary {
    /// Where Steam's installer normally puts Steam, relative to `drive_c`: the folder the Steam
    /// recipe installs to and the folder its pin and every Steam path in a recipe name.
    public static let defaultFolder = "Program Files (x86)/Steam"
    /// Where Steam's installer puts it instead when the environment's 32-bit ProgramFilesDir is
    /// missing, or when an earlier install recorded that folder (highball#695).
    static let fallbackFolder = "Program Files/Steam"

    /// Path of the Windows Steam install inside a bottle, if present.
    public static func steamRoot(of bottle: Bottle) -> URL? {
        steamRoot(driveC: bottle.driveC)
    }

    /// Path of the Windows Steam install under a `drive_c` we only have the path of: Program Files
    /// (x86)\Steam, else Program Files\Steam. Steam's installer (NSIS) takes the folder an earlier
    /// install recorded, or the 32-bit ProgramFilesDir, and falls back to the 64-bit Program Files
    /// when that value is missing. Highball looked in (x86) alone, so a Steam in the 64-bit folder
    /// read as no Steam at all: Install Steam came back, Open Steam failed and the library was empty
    /// (highball#695). The 64-bit folder counts only when the (x86) one has no steam.exe, so an
    /// environment with Steam in (x86) reads as before. A steam.exe that is there at all decides,
    /// whatever its contents: one cut short by an interrupted self-update keeps the library
    /// (`isInstalled` is the check that says it needs the installer again).
    static func steamRoot(driveC: URL) -> URL? {
        installedFolder(driveC: driveC).map { driveC.appending(path: $0) }
    }

    /// The `drive_c`-relative folder holding the environment's steam.exe, nil without one.
    private static func installedFolder(driveC: URL) -> String? {
        [defaultFolder, fallbackFolder].first { FileManager.default.fileExists(atPath: driveC.appending(path: "\($0)/steam.exe").path) }
    }

    /// True when the environment's Steam is one its installer put in Program Files\Steam, with no
    /// steam.exe in Program Files (x86)\Steam (highball#695). What picks among environments, and
    /// what a Steam with no record of its install reaches, asks it, so that an environment with
    /// Steam in (x86) decides as before.
    public static func isInProgramFiles(_ bottle: Bottle) -> Bool {
        installedFolder(driveC: bottle.driveC) == fallbackFolder
    }

    /// The Steam folder to start, read or point at: the installed one (`steamRoot`), or Program
    /// Files (x86)\Steam when there is none, where an install puts it and a message names it.
    public static func steamFolder(of bottle: Bottle) -> URL { steamFolder(driveC: bottle.driveC) }

    static func steamFolder(driveC: URL) -> URL {
        steamRoot(driveC: driveC) ?? driveC.appending(path: defaultFolder)
    }

    /// The steam.exe in `steamFolder`: the one Highball starts Steam with, and the one an install
    /// flow writes when no Steam is there yet.
    public static func steamExecutable(of bottle: Bottle) -> URL { steamExecutable(driveC: bottle.driveC) }

    static func steamExecutable(driveC: URL) -> URL {
        steamFolder(driveC: driveC).appending(path: "steam.exe")
    }

    /// Steam counts as installed when its steam.exe is a Windows executable, not merely a file: an
    /// empty or truncated one, the leftover of an interrupted self-update, showed Open Steam and then
    /// a crash alert proposing another graphics mode (highball#245). The file checked is the one
    /// `steamRoot` picks, so a truncated (x86) steam.exe beside a whole one in Program Files reads as
    /// not installed. The (x86) one is what the last install there wrote. Taking the Program Files
    /// copy instead would start Steam from one folder and read its library from the other. The
    /// installer the row then offers writes the folder checked here again, so a whole client comes
    /// back where the library is read: the Steam recipe aims it at (x86), and a registry value it
    /// writes under (x86)\Steam names Program Files\Steam when the environment's Steam is only there
    /// (`RecipeRunner`, `resolve(windowsPath:)`). A cut-short steam.exe in Program Files is thus
    /// repaired in place and its games stay, where an install into (x86) would have put an empty
    /// client in front of them (highball#695). With no Steam at all the install goes to (x86).
    public static func isInstalled(in bottle: Bottle) -> Bool { isInstalled(driveC: bottle.driveC) }

    static func isInstalled(driveC: URL) -> Bool {
        PEExportName.isWindowsExecutable(at: steamExecutable(driveC: driveC))
    }

    /// A `drive_c`-relative path under Program Files (x86)\Steam, the folder recipes and Highball's
    /// pins name ("Program Files (x86)/Steam/steam.exe", a game's file in steamapps/common), in the
    /// Steam the environment has: the same path under Program Files\Steam when that is where its
    /// installer put Steam and nothing is at the named path, or the path names the Steam folder
    /// itself (highball#695). The Steam pin, a launcher's installed check and a game's fix then find
    /// Steam where it is. Any other path, any path below the folder that is there, a path that climbs
    /// out with `..`, and every path in an environment with Steam in (x86) come back as `driveC` +
    /// `path`, as before.
    public static func resolve(_ path: String, driveC: URL) -> URL {
        let named = driveC.appending(path: path)
        guard let r = path.range(of: defaultFolder, options: [.anchored, .caseInsensitive]),
              r.upperBound == path.endIndex || path[r.upperBound] == "/" else { return named }
        let rest = path[r.upperBound...]
        guard !rest.split(separator: "/").contains("..") else { return named }
        // The Steam folder itself goes where steam.exe is, whatever is at the named folder: the Steam recipe's NSIS
        // value names it, and a leftover (x86)\Steam with no steam.exe (a fix 0.10.32 applied can leave one) kept that
        // value at (x86), away from the Steam whose games are in Program Files\Steam (the review of 0.10.33).
        let folderItself = rest.allSatisfy { $0 == "/" }
        guard folderItself || !FileManager.default.fileExists(atPath: named.path), installedFolder(driveC: driveC) == fallbackFolder else { return named }
        return driveC.appending(path: fallbackFolder + rest)
    }

    /// `resolve` for a Windows path (`C:\Program Files (x86)\Steam\steamapps\common\<game>\...`), such
    /// as a registry value named after a file Steam starts, which Wine matches against the path the
    /// program runs from: `C:\Program Files\Steam\...` when `resolve` moves it there, else as written.
    public static func resolve(windowsPath: String, driveC: URL) -> String {
        let prefix = #"C:\Program Files (x86)\Steam"#
        guard let r = windowsPath.range(of: prefix, options: [.anchored, .caseInsensitive]),
              r.upperBound == windowsPath.endIndex || windowsPath[r.upperBound] == "\\" else { return windowsPath }
        let rest = windowsPath[r.upperBound...]
        let path = defaultFolder + rest.replacingOccurrences(of: "\\", with: "/")
        guard resolve(path, driveC: driveC) != driveC.appending(path: path) else { return windowsPath }
        return #"C:\Program Files\Steam"# + rest
    }

    /// All games known to the bottle's Steam library folders: the one inside the environment and
    /// every folder Steam's library list adds to it.
    public static func games(in bottle: Bottle) -> [SteamGame] {
        guard let root = steamRoot(of: bottle) else { return [] }
        return games(steamRoot: root, bottleURL: bottle.url)
    }

    static func games(steamRoot root: URL, bottleURL: URL) -> [SteamGame] {
        var seen = Set<Int>(), games: [SteamGame] = []
        for library in libraryFolders(steamRoot: root, bottleURL: bottleURL) {
            // Resolved first: players move steamapps to an external disk and leave a symlink in its
            // place, and FileManager's URL listing refuses a symlink ("Not a directory"), so the
            // whole library read as empty (highball-db#316, steamapps on /Volumes/MEDIA_DEV).
            let steamapps = library.appending(path: "steamapps").resolvingSymlinksInPath()
            guard let entries = try? FileManager.default.contentsOfDirectory(at: steamapps, includingPropertiesForKeys: nil) else { continue }
            for url in entries where url.lastPathComponent.hasPrefix("appmanifest_") && url.pathExtension == "acf" {
                guard let game = parseManifest(url, libraryRoot: library),
                      game.appid != 228980,                       // Steamworks Common Redistributables, not a game
                      seen.insert(game.appid).inserted else { continue }   // the environment's own copy wins
                games.append(game)
            }
        }
        return games.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// The Steam library folders of a bottle: the one inside the environment first, then the
    /// ones Steam's `libraryfolders.vdf` names, in Steam's order. Steam writes those as Windows
    /// paths (`D:\SteamLibrary`), which the bottle's drive letters turn back into Mac paths; a
    /// letter the bottle does not map, or a folder that is not there (an external disk left at
    /// home), is skipped. Before this a game installed in a second library folder never reached
    /// the library at all (highball-db#316, a Steam library on /Volumes/MEDIA_DEV). Steam keeps the
    /// list in `config` too, the only copy left where `steamapps` itself can't be read, such as a
    /// Finder alias left in its place (highball#603).
    static func libraryFolders(steamRoot root: URL, bottleURL: URL) -> [URL] {
        var folders = [root.standardizedFileURL]
        let lists = ["steamapps/libraryfolders.vdf", "config/libraryfolders.vdf"]
            .compactMap { try? String(contentsOf: root.appending(path: $0), encoding: .utf8) }
        for path in lists.flatMap(libraryPaths(in:)) {
            guard let url = unixURL(windowsPath: path, bottleURL: bottleURL)?.standardizedFileURL,
                  !folders.contains(url),
                  FileManager.default.fileExists(atPath: url.appending(path: "steamapps").path) else { continue }
            folders.append(url)
        }
        return folders
    }

    /// The `steamapps` folder of each library folder, the environment's own first, symlinks
    /// resolved: where Steam writes its install records. The library's watcher covers all of
    /// them, since an install into a second library folder (an external drive) used to reach
    /// the game's page only with the next full refresh (highball#286).
    public static func steamappsDirectories(of bottle: Bottle) -> [URL] {
        guard let root = steamRoot(of: bottle) else { return [] }
        return steamappsDirectories(steamRoot: root, bottleURL: bottle.url)
    }

    static func steamappsDirectories(steamRoot root: URL, bottleURL: URL) -> [URL] {
        libraryFolders(steamRoot: root, bottleURL: bottleURL).map { $0.appending(path: "steamapps").resolvingSymlinksInPath() }
    }

    /// A cheap fingerprint of the install records: each appmanifest's path and modification date
    /// across the library folders. Steam writes a record as an install starts, advances and
    /// finishes, so the Steam client watch compares this every few seconds and catches what the
    /// directory watcher cannot hear, such as a library folder added while the app runs or a
    /// steamapps Steam recreated under a watch. In highball#286 an Age of Empires II HD install
    /// finished in Steam while its page kept offering Install.
    public static func installSignature(of bottle: Bottle) -> String {
        guard let root = steamRoot(of: bottle) else { return "" }
        return installSignature(steamRoot: root, bottleURL: bottle.url)
    }

    static func installSignature(steamRoot root: URL, bottleURL: URL) -> String {
        var records: [String] = []
        for steamapps in steamappsDirectories(steamRoot: root, bottleURL: bottleURL) {
            let entries = (try? FileManager.default.contentsOfDirectory(at: steamapps, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            for url in entries where url.lastPathComponent.hasPrefix("appmanifest_") && url.pathExtension == "acf" {
                let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                records.append("\(url.path) \(date?.timeIntervalSince1970 ?? 0)")
            }
        }
        return records.sorted().joined(separator: "\n")
    }

    /// The Windows path Steam knows a library folder by (`D:\SteamLibrary`), from its
    /// libraryfolders.vdf, or nil when the list does not name it.
    static func windowsLibraryPath(of library: URL, bottleURL: URL) -> String? {
        guard let root = steamRoot(driveC: bottleURL.appending(path: "drive_c", directoryHint: .isDirectory)) else { return nil }
        let want = library.standardizedFileURL.path
        let lists = ["steamapps/libraryfolders.vdf", "config/libraryfolders.vdf"]
            .compactMap { try? String(contentsOf: root.appending(path: $0), encoding: .utf8) }
        return lists.flatMap(libraryPaths(in:)).first { unixURL(windowsPath: $0, bottleURL: bottleURL)?.standardizedFileURL.path == want }
            .map { $0.hasSuffix("\\") ? String($0.dropLast()) : $0 }
    }

    /// The `"path"` values of a libraryfolders.vdf, their doubled backslashes made single.
    static func libraryPaths(in text: String) -> [String] {
        text.matches(of: #/"path"\s+"([^"]*)"/#).map { String($0.1).replacingOccurrences(of: "\\\\", with: "\\") }
    }

    /// A Windows path through the bottle's drive letters: `dosdevices/d:` is a symlink to the Mac
    /// folder the letter stands for (`c:` to `../drive_c`, `z:` to `/`), so the path's components
    /// go on the end of that. nil for a letter the bottle does not map.
    static func unixURL(windowsPath: String, bottleURL: URL) -> URL? {
        let parts = windowsPath.split(separator: "\\", omittingEmptySubsequences: true).map(String.init)
        guard let drive = parts.first, drive.count == 2, drive.hasSuffix(":"), let letter = drive.first?.lowercased() else { return nil }
        let dosdevices = bottleURL.appending(path: "dosdevices", directoryHint: .isDirectory)
        var base: URL
        if let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: dosdevices.appending(path: "\(letter):").path) {
            base = dest.hasPrefix("/") ? URL(fileURLWithPath: dest, isDirectory: true) : dosdevices.appending(path: dest, directoryHint: .isDirectory)
        } else if letter == "c" {
            base = bottleURL.appending(path: "drive_c", directoryHint: .isDirectory)
        } else if letter == "z" {
            base = URL(fileURLWithPath: "/", isDirectory: true)
        } else {
            return nil
        }
        for part in parts.dropFirst() { base = base.appending(path: part, directoryHint: .isDirectory) }
        return base
    }

    /// Minimal ACF (Valve KeyValues) reader: flat `"key" "value"` pairs are all we need.
    static func parseManifest(_ url: URL, libraryRoot: URL? = nil) -> SteamGame? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        var fields: [String: String] = [:]
        let pattern = #/"([A-Za-z]+)"\s+"([^"]*)"/#
        for match in text.matches(of: pattern) where fields[String(match.1)] == nil {
            fields[String(match.1)] = String(match.2)
        }
        guard let appidText = fields["appid"], let appid = Int(appidText), let name = fields["name"] else { return nil }
        let played = TimeInterval(fields["LastPlayed"] ?? "") ?? 0
        return SteamGame(
            appid: appid,
            name: name,
            installdir: fields["installdir"] ?? "",
            sizeOnDisk: Int64(fields["SizeOnDisk"] ?? "") ?? 0,
            stateFlags: Int(fields["StateFlags"] ?? "") ?? 0,
            lastPlayed: played > 0 ? Date(timeIntervalSince1970: played) : nil,
            libraryRoot: libraryRoot,
            launcherPath: fields["LauncherPath"],
            lastOwner: UInt64(fields["LastOwner"] ?? "").flatMap { $0 == 0 ? nil : $0 }
        )
    }
}

// MARK: - Compatibility database (db/games entries from highball-db)

/// One entry of the open compatibility database, as published in highball-db `db/games/*.json`.
public struct GameDBEntry: Codable, Sendable {
    public struct AnticheatInfo: Codable, Sendable {
        public var names: [String]
        public var macVerdict: String?
        public var note: String?
    }
    public var id: String
    public var title: String
    public var steam_appid: Int?
    /// Legendary's app name for the Epic copy (#63: an Epic copy of a row's game matched nothing,
    /// so Play never asked for D3DMetal and DXMT refused the DirectX 12 game).
    public var epic_app_name: String?
    public var status: String       // verified-local | reported-upstream | community | blocked-anticheat | blocked-publisher
    public var renderer: Renderer?
    /// The game draws with Vulkan directly (The Sims Legacy Collection): every graphics mode is a
    /// Direct3D layer, so none applies, and the page must say so instead of offering a choice (#44).
    public var nativeVulkan: Bool?
    public var provenance: String?
    public var notes: String?
    public var anticheat: AnticheatInfo?
    /// The date of the last local verification, "YYYY-MM-DD".
    public var lastVerified: String?
    /// Extra arguments appended to the game's launch (Steam forwards -applaunch trailing args
    /// to the game). Data, not code: game-specific knowledge stays in the db (issue #21's
    /// windowed workaround for legacy CS:GO's macOS 26 fullscreen freeze is the first user).
    public var launchArgs: [String]?
    /// Apply launchArgs only at or above this macOS version ("26.0"). A workaround for one OS
    /// must not change behaviour for users where the game already works (14.x fullscreen is
    /// fine); nil means the args apply everywhere.
    public var launchArgsMinMacOS: String?
    /// `renderer` applies at or above this macOS version ("15.0"); below it `rendererBelow`
    /// applies instead (nil there means the bottle's own setting). DXMT wants macOS 15 or newer
    /// and paints nothing on 14, so a verdict taken on a newer OS must not send an older Mac to
    /// a black screen. Data, not code: the row decides.
    public var rendererMinMacOS: String?
    public var rendererBelow: Renderer?
    /// The machine and build the verdict was taken on, for the game page's sentence: "Verified
    /// on an M1 Pro. About 70 frames per second on macOS 26.6.2". Free-text `provenance` stays
    /// for the site; this is the structured part the app can compare with the reader's Mac.
    public struct VerifiedOn: Codable, Sendable, Equatable {
        public var chip: String?       // "Apple M1 Pro"
        public var macos: String?      // "26.6.2"
        public var engine: String?     // engine id
        public var fps: String?        // "about 70", "60 to 82"; words, never a computed number
        public init(chip: String? = nil, macos: String? = nil, engine: String? = nil, fps: String? = nil) {
            self.chip = chip; self.macos = macos; self.engine = engine; self.fps = fps
        }
    }
    public var verified: VerifiedOn?
    /// Per-renderer outcomes ("works", "fails", ...) with a detail sentence, the data nobody
    /// else publishes; the game page shows them under "Why these settings?".
    public struct RendererResult: Codable, Sendable, Equatable {
        public var verdict: String
        public var detail: String?
    }
    public var rendererResults: [String: RendererResult]?
    /// A native macOS edition. Highball marks the ones on Steam (the same purchase); `available:
    /// false` marks a Mac port that no longer runs, which outranks the store's flag (MacSteamBuild).
    public var nativeMac: NativeMacInfo?
    /// A sentence the activity strip shows under the running game while it starts, for a game
    /// whose own loading is long enough that a player would think it failed: Microsoft Flight
    /// Simulator 2024 on the arm64 engine prepares its shaders for 6 to 7 minutes behind a still
    /// window, after its process has appeared and Highball's start sheet has closed. Shown for
    /// `startNoticeMinutes` after that, 15 when the row does not say. Data, not code.
    public var startNotice: String?
    public var startNoticeMinutes: Int?

    /// Any kind of block: kernel anti-cheat, or a publisher that stops the game on macOS on purpose
    /// (World of Warships). The game cannot run, so no renderer advice and no Play.
    public var isBlocked: Bool { status.hasPrefix("blocked-") }

    /// The renderer the row recommends on the given OS version, nil for "the bottle's own".
    public func effectiveRenderer(osMajor: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion) -> Renderer? {
        guard let gate = rendererMinMacOS, let want = Int(gate.split(separator: ".").first ?? "") else { return renderer }
        return osMajor >= want ? renderer : rendererBelow
    }

    /// The launch args that apply on the given OS version. Pure for testability.
    public func effectiveLaunchArgs(osMajor: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion) -> [String] {
        guard let args = launchArgs else { return [] }
        if let gate = launchArgsMinMacOS, let want = Int(gate.split(separator: ".").first ?? "") {
            guard osMajor >= want else { return [] }
        }
        return args
    }
}

public struct GameDB: Sendable {
    public let byAppID: [Int: GameDBEntry]
    /// Rows by Legendary app name, for Epic copies.
    public let byEpicAppName: [String: GameDBEntry]
    /// Rows by normalized title, the fallback for a copy from a store the row does not name.
    public let byTitle: [String: GameDBEntry]
    /// Rows by title with the spaces removed too: a program added from its executable is named
    /// after the file, "HogwartsLegacy", not "Hogwarts Legacy" (highball-db#48).
    public let byCompactTitle: [String: GameDBEntry]

    /// Default lookup locations for a CLI/dev context: a sibling highball-db checkout, or ./db/games.
    public static func defaultDirectories() -> [URL] {
        ["../highball-db/db/games", "db/games"].map { URL(fileURLWithPath: $0) }
    }

    public init(directories: [URL]) {
        var index: [Int: GameDBEntry] = [:], epic: [String: GameDBEntry] = [:], titles: [String: GameDBEntry] = [:]
        for dir in directories {
            guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { continue }
            for file in files where file.pathExtension == "json" {
                guard let data = try? Data(contentsOf: file),
                      let entry = try? JSONDecoder().decode(GameDBEntry.self, from: data) else { continue }
                if let appid = entry.steam_appid { index[appid] = entry }
                if let name = entry.epic_app_name { epic[name] = entry }
                let key = Self.normalizedTitle(entry.title)
                if !key.isEmpty, titles[key] == nil { titles[key] = entry }
            }
        }
        byAppID = index; byEpicAppName = epic; byTitle = titles
        var compact: [String: GameDBEntry] = [:]
        for (key, entry) in titles { let c = key.replacingOccurrences(of: " ", with: ""); if compact[c] == nil { compact[c] = entry } }
        byCompactTitle = compact
    }

    public subscript(appid: Int) -> GameDBEntry? { byAppID[appid] }

    /// Lowercased letters, digits and single spaces, apostrophes dropped: "Marvel's Guardians of
    /// the Galaxy™" and "Marvels Guardians Of The Galaxy" are the same title. Exact after that,
    /// never fuzzy.
    public static func normalizedTitle(_ title: String) -> String {
        let apostrophes: Set<Unicode.Scalar> = ["'", "\u{2019}", "\u{2018}"]
        let kept = title.lowercased().unicodeScalars.compactMap { scalar -> Character? in
            if apostrophes.contains(scalar) { return nil }
            return CharacterSet.alphanumerics.contains(scalar) ? Character(scalar) : " "
        }
        return String(kept).split(separator: " ").joined(separator: " ")
    }

    /// The row for a library item, whatever store it came from: the Steam id first (for a GOG copy,
    /// the Steam id GOG's database gives it), then the Epic app name, then the normalized title. Nil for a program the database does not know.
    public func entry(for item: LibraryItem) -> GameDBEntry? {
        if let appid = item.steamAppID ?? item.gogSteamAppID, let e = byAppID[appid] { return e }
        if let name = item.epicAppName, let e = byEpicAppName[name] { return e }
        let normalized = Self.normalizedTitle(item.title)
        if let e = byTitle[normalized] { return e }
        return byCompactTitle[normalized.replacingOccurrences(of: " ", with: "")]
    }

    /// The row for an Epic copy, as its tile finds it (`entry(for:)`): the Epic app name, then the title. An Epic
    /// launch looked the app name up alone, which most rows do not name, so the launch of Hogwarts Legacy or Cyberpunk
    /// 2077 from Epic left out their fix's variables and the row's launch arguments (found by reading, the review of
    /// 0.10.33).
    public func entry(forEpicApp appName: String, title: String) -> GameDBEntry? {
        entry(for: LibraryItem(source: .epic, id: "epic:\(appName)", title: title, bottleName: nil, installed: true, epicAppName: appName))
    }

    /// What an Epic launch adds to Legendary's own variables and arguments (AppState.epicPlay): the row its tile finds,
    /// the variables that row's fix scoped to it in this environment (highball#198), and the row's launch arguments
    /// then the player's from the game's page, as for Steam games. Epic games had no way to pass arguments short of
    /// editing Legendary's config.ini by hand (a player on Discord, 2026-10-26).
    public func epicLaunchExtras(app: String, title: String, settings: BottleSettings, playerArguments: [String],
                                 osMajor: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion)
        -> (row: GameDBEntry?, environment: [String: String], arguments: [String]) {
        let row = entry(forEpicApp: app, title: title)
        return (row, settings.environment(forGame: row?.id), (row?.effectiveLaunchArgs(osMajor: osMajor) ?? []) + playerArguments)
    }
}
