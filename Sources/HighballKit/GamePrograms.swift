import Foundation

/// The programs a game runs, for the settings Wine keeps per program name (DisplayModeEmulation's
/// `AppDefaults\<exe>`). The largest .exe in the game's folder (PEIcon.bestExecutable) is a guess,
/// and a program that only sits in the folder can win it: Mount & Blade II: Bannerlord's Digital
/// Companion, a DLC that puts a program of its own in the game's folder, outweighed
/// TaleWorlds.MountAndBlade.Launcher.exe, which Steam starts, and Bannerlord.exe, which that
/// launcher starts from beside itself. Emulate display mode changes was written for the companion
/// alone, and fullscreen still switched the Mac's display (highball#963). Steam's own data names
/// the program it starts, in each launch entry for Windows.
public enum GamePrograms {
    /// The game's programs, the one Steam starts by default first:
    /// - each program a Windows launch entry names, found in the folder;
    /// - the programs beside each of those, where a launcher finds the game it starts, leaving out
    ///   installers, crash handlers and redistributables (PEIcon.notTheGame);
    /// - the guess, last, so a game whose launch entries name nothing on disk, or whose launcher
    ///   sits apart from the game, still reaches the program it reached before.
    /// One program per file name, since Wine's per-program settings go by name.
    public static func programs(in folder: URL, launchExecutables: [String], guess: URL?) -> [URL] {
        var out: [URL] = []
        var names: Set<String> = []
        func add(_ url: URL) {
            if names.insert(url.lastPathComponent.lowercased()).inserted { out.append(url) }
        }
        let launched = launchExecutables.compactMap { resolve($0, in: folder) }
        launched.forEach(add)
        launched.forEach { siblings(of: $0).forEach(add) }
        if let guess { add(guess) }
        return out
    }

    /// The file a launch entry names, under `folder`, with either separator and in any letter
    /// case: Steam writes Windows paths, and Windows does not care about case. Nil for anything
    /// but an existing .exe inside the folder.
    public static func resolve(_ relative: String, in folder: URL) -> URL? {
        let parts = relative.split(whereSeparator: { $0 == "\\" || $0 == "/" }).map(String.init).filter { $0 != "." }
        guard let last = parts.last, last.lowercased().hasSuffix(".exe"), !parts.contains(".."), !relative.contains(":") else { return nil }
        let fm = FileManager.default
        var url = folder
        for part in parts {
            let exact = url.appending(path: part)
            if fm.fileExists(atPath: exact.path) { url = exact; continue }
            guard let match = (try? fm.contentsOfDirectory(atPath: url.path))?.first(where: { $0.lowercased() == part.lowercased() }) else { return nil }
            url = url.appending(path: match)
        }
        return isFile(url) ? url : nil
    }

    /// The other programs in a program's folder, by name. Not the AppleDouble copies a Mac
    /// leaves beside files ("._Game.exe").
    static func siblings(of exe: URL) -> [URL] {
        let dir = exe.deletingLastPathComponent()
        return ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
            .filter { $0.lowercased().hasSuffix(".exe") && !$0.hasPrefix(".") }
            .sorted { $0.lowercased() < $1.lowercased() }
            .map { dir.appending(path: $0) }
            .filter { !PEIcon.isNotTheGame($0) && isFile($0) }
    }

    private static func isFile(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && !isDir.boolValue
    }
}
