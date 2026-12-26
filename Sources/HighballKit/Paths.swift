import Darwin
import Foundation

/// GitHub repo that receives community compatibility reports (owner/name).
public let reportRepo = "gauthierpiarrette/highball-db"

/// Filesystem layout for everything Gin owns. Mirrors the spike layout under
/// `~/Library/Application Support/Gin`, overridable with `HIGHBALL_HOME` for tests.
public struct HighballPaths: Sendable {
    public let home: URL
    /// A location the user chose that is not there right now (its drive unplugged, #24): the app
    /// runs on the default home for the moment, says so, and never treats it as a first run.
    public let unavailableConfiguredHome: URL?

    /// `~/Library/Application Support/Highball`, the home unless one is chosen.
    public static var defaultHome: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "Highball", directoryHint: .isDirectory)
    }
    /// The pointer to a chosen location, at the fixed default home so the app and the CLI read the
    /// same one (UserDefaults is per bundle). `{"home": "/Volumes/Games/Highball"}`.
    public static var configFile: URL { defaultHome.appending(path: "config.json") }

    public init(home: URL? = nil) {
        let env = ProcessInfo.processInfo.environment["HIGHBALL_HOME"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        let chosen = Self.configuredHome()
        let r = Self.resolve(explicit: home, env: env, configured: chosen,
                             reachable: chosen.map { FileManager.default.fileExists(atPath: $0.path) } ?? false,
                             defaultHome: Self.defaultHome)
        self.home = r.home; self.unavailableConfiguredHome = r.unavailable
    }

    /// Precedence, most explicit first: the caller's, `HIGHBALL_HOME`, the chosen location when its
    /// folder is there, else the default (with the chosen one reported as unavailable).
    public static func resolve(explicit: URL?, env: URL?, configured: URL?, reachable: Bool, defaultHome: URL) -> (home: URL, unavailable: URL?) {
        if let explicit { return (explicit, nil) }
        if let env { return (env, nil) }
        if let configured { return reachable ? (configured, nil) : (defaultHome, configured) }
        return (defaultHome, nil)
    }

    public static func configuredHome(from file: URL = configFile) -> URL? {
        guard let data = try? Data(contentsOf: file),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let path = obj["home"] as? String, !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    /// Records a chosen location, or with nil goes back to the default.
    public static func setConfiguredHome(_ url: URL?, file: URL = configFile) throws {
        if let url {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: ["home": url.standardizedFileURL.path], options: [.prettyPrinted])
            try data.write(to: file, options: .atomic)
        } else {
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// Why a folder cannot hold Highball's data, or nil when it can. The folder must exist and be
    /// writable, must not sit inside the default home (which would move the data into itself), and
    /// the volume must do the two things Wine needs: symbolic links, for an environment's drive
    /// letters, and an execute bit that survives, because the engine's own binaries run from here.
    ///
    /// Those last two are probed rather than inferred. The previous check read
    /// `volumeSupportsSymbolicLinks` and refused exFAT by name, but macOS reports exFAT as
    /// supporting symbolic links and does in fact create them, so the check never fired and the
    /// refusal the release notes promised never happened. Measured 2026-09-09 on an exFAT volume:
    /// the flag reads true, links are created, and a bottle moved there launches and runs. Asking
    /// the volume directly also catches what a format name never could.
    ///
    /// A network share is not refused. Prefixes there have locking and speed problems of their
    /// own, so `locationWarning` tells the picker; the folder can still be used.
    public static func locationProblem(_ url: URL, defaultHome: URL = defaultHome) -> String? {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else { return "That folder does not exist." }
        guard fm.isWritableFile(atPath: url.path) else { return "Highball cannot write in that folder." }
        let target = url.standardizedFileURL.path + "/", base = defaultHome.standardizedFileURL.path + "/"
        if target.hasPrefix(base) || base.hasPrefix(target) { return "Pick a folder outside Highball's own data folder." }
        if let why = windowsPathProblem(url) { return why }
        if (try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly == true {
            return "That volume is read only."
        }
        // FAT32 stops at one byte under 4 GiB per file, and game files pass that routinely. macOS
        // reports the real limit, so this asks rather than matching on a format name (measured
        // 2026-09-09: FAT32 4294967295, exFAT and APFS effectively unlimited).
        if let max = (try? url.resourceValues(forKeys: [.volumeMaximumFileSizeKey]))?.volumeMaximumFileSize,
           max < 4 << 30 {
            return "That drive cannot store a file larger than \(max >> 30) GB, and game files are often bigger. Format it as APFS, or pick another drive."
        }
        return volumeProblem(url)
    }

    /// Why Wine cannot reach a folder through its Windows paths, or nil. Windows drops a trailing
    /// period or space from every folder name and refuses <>:"|?* and control characters, and Wine
    /// does the same when it turns a Mac path into a Windows one. A home folder named "a." became
    /// Z:\Users\a, which does not exist, so the very first Windows setup failed with "could not load
    /// kernel32.dll" (exit 53) on every try and Repair repeated it (highball#547, #446). Reproduced
    /// 2026-10-29 with a folder named "u." on engine r28; the same tree without the period boots.
    public static func windowsPathProblem(_ url: URL) -> String? {
        for part in url.standardizedFileURL.pathComponents where part != "/" {
            let bad = part.hasSuffix(".") || part.hasSuffix(" ")
                || part.unicodeScalars.contains { "<>:\"|?*".unicodeScalars.contains($0) || $0.value < 0x20 }
            if bad {
                return "Wine can't use Highball's folder because the folder \"\(part)\" in its path has a name Windows can't use (it ends with a period or a space, or holds one of <>:\"|?*). In Highball's settings, under Environments, use Change… to keep Highball's data in a folder outside it, such as one in /Users/Shared."
            }
        }
        return nil
    }

    /// Why a usable folder is still a poor place for a prefix, or nil. Shown before the move,
    /// never as a hard stop.
    public static func locationWarning(_ url: URL) -> String? {
        guard isNetworkVolume(url) else { return nil }
        return "This folder is on a network share. Games can be slower there, and file locks sometimes get in the way. You can still use it."
    }

    /// Unknown paths fail closed as local, so a missing folder is not a scare.
    static func isNetworkVolume(_ url: URL) -> Bool {
        var st = statfs()
        guard statfs(url.path, &st) == 0 else { return false }
        return UInt32(st.f_flags) & UInt32(MNT_LOCAL) == 0
    }

    /// Makes and removes a scratch folder inside `url` to check what Wine actually needs from the
    /// volume. Leaves nothing behind, including when a check fails.
    static func volumeProblem(_ url: URL, uuid: String = UUID().uuidString) -> String? {
        let fm = FileManager.default
        let probe = url.appending(path: ".highball-probe-" + uuid.prefix(8))
        defer { try? fm.removeItem(at: probe) }
        do { try fm.createDirectory(at: probe, withIntermediateDirectories: true) }
        catch { return "Highball cannot write in that folder." }
        do { try fm.createSymbolicLink(atPath: probe.appending(path: "link").path, withDestinationPath: "target") }
        catch {
            return "That drive cannot hold a Windows environment: an environment's drive letters are symbolic links, and this volume does not support them. Format it as APFS, or pick another drive."
        }
        // Wine's C: is dosdevices/c: → drive_c. A share can allow `link` and still reject a colon.
        do {
            try fm.createDirectory(at: probe.appending(path: "drive_c"), withIntermediateDirectories: true)
            try fm.createSymbolicLink(atPath: probe.appending(path: "c:").path, withDestinationPath: "drive_c")
        } catch {
            return "That drive cannot hold a Windows environment: an environment's drive letters are files named c:, and this volume does not allow a colon in a name. Pick a folder on this Mac, an APFS disk, or a network share that keeps Unix file names."
        }
        let bin = probe.appending(path: "bin")
        guard fm.createFile(atPath: bin.path, contents: Data("#!/bin/sh\nexit 0\n".utf8),
                            attributes: [.posixPermissions: 0o755]) else {
            return "Highball cannot write in that folder."
        }
        let mode = ((try? fm.attributesOfItem(atPath: bin.path))?[.posixPermissions] as? NSNumber)?.uint16Value ?? 0
        guard mode & 0o100 != 0 else {
            return "That drive cannot hold a Windows environment: Highball runs its engine from here, and this volume does not keep the execute permission. Format it as APFS, or pick another drive."
        }
        return nil
    }

    public var downloads: URL { home.appending(path: "downloads", directoryHint: .isDirectory) }
    public var engines: URL { home.appending(path: "engines", directoryHint: .isDirectory) }
    public var bottles: URL { home.appending(path: "bottles", directoryHint: .isDirectory) }
    public var logs: URL { home.appending(path: "logs", directoryHint: .isDirectory) }
    public var manifests: URL { home.appending(path: "manifests", directoryHint: .isDirectory) }
    /// Staging for bottles on their way out. A sibling of `bottles/` rather than a child, so
    /// nothing that enumerates bottles ever sees a half-purged tree, and inside `home` rather
    /// than `~/.Trash` so the move is always same-filesystem — `rename(2)` cannot cross one,
    /// and Finder could not empty an undeletable prefix anyway.
    public var trash: URL { home.appending(path: ".trash", directoryHint: .isDirectory) }
    /// Copies of game saves Highball made before deleting something that held them, made on
    /// demand and never cleared by Highball.
    public var saveBackups: URL { home.appending(path: "save-backups", directoryHint: .isDirectory) }

    public func engine(_ id: String) -> URL { engines.appending(path: id, directoryHint: .isDirectory) }
    public func bottle(_ name: String) -> URL { bottles.appending(path: name, directoryHint: .isDirectory) }

    public func ensure() throws {
        for dir in [home, downloads, engines, bottles, logs, manifests, trash] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        excludeFromSpotlight()
    }

    /// Keeps Spotlight out of the engines and environments. A game install is tens or hundreds of
    /// gigabytes of files nobody searches for, and indexing them costs real time: after a 75 GB
    /// install on 2026-09-09 mds_stores sat at 55% with the load average above 300, the machine was
    /// unusable for minutes, and a game launched into it looked like it had hung. The marker file
    /// is the documented way to say "never index this subtree" and costs nothing when Spotlight is
    /// already off.
    func excludeFromSpotlight() {
        let marker = home.appending(path: ".metadata_never_index")
        guard !FileManager.default.fileExists(atPath: marker.path) else { return }
        FileManager.default.createFile(atPath: marker.path, contents: nil)
    }

    /// Whether this home holds anything worth moving.
    public var hasData: Bool {
        let fm = FileManager.default
        return [engines, bottles].contains { (try? fm.contentsOfDirectory(atPath: $0.path))?.contains { !$0.hasPrefix(".") } == true }
    }
}

/// Builds a pre-filled GitHub bug-report URL: system info and a digest of the most relevant
/// log land in the issue form (field ids: what/chip/version/log in .github/ISSUE_TEMPLATE/bug.yml),
/// so every report arrives with the context that triage always needs.
public enum BugReport {
    /// Strings that prove a log recorded a real graphics-stack launch. Backend names only —
    /// never a game or exe name, so this keeps working for titles nobody has heard of.
    ///
    /// Picking the log by CONTENT rather than by filename is the whole point. A game that can
    /// only be started from a launcher's own UI (legacy CS:GO's CEG chooser) never gets a wine
    /// log of its own: Wine hands the entire process tree one pipe, so the game's DXVK output
    /// lands in the LAUNCHER's log. The previous picker skipped launcher logs by name and so
    /// attached the one file guaranteed not to mention the game — in issue #21 that was a
    /// wineboot log, and it cost four rounds of guessing.
    static let backendMarkers = [
        "info:  Game:",             // DXVK/d9vk banner: names the exe that created the device
        "DXVK-Kegworks",
        "DXVK:",
        "Found config file:",
        "Effective configuration:",
        "winemetal",                // DXMT
        "D3DMetal",
        "wined3d_adapter_create",
        "gl.renderer:",
        "gl.version:",
        "gl.vendor:",
        "OpenGL renderer",
    ]

    /// Kept in the digest for context, but deliberately NOT used to choose a log: every wine
    /// process emits `init_peb starting`, so treating it as a backend signal would make almost
    /// any log "informative" and collapse selection back to newest-wins.
    static let contextMarkers = ["init_peb starting"]

    static let errorMarkers = ["err:", "[mvk-error]", "Assertion Failed", "Backtrace:", "OpenGL error"]
    /// Wine shouts these on every single launch and they have never explained a failure. Left in
    /// the budget they crowd the real errors out: one issue #21 log carries 24 HID lines and 740
    /// identical font-handle lines before anything diagnostic.
    static let benignMarkers = [
        "handle_DeviceMatchingCallback",
        "kerberos_LsaApInitializePackage",
        "ntlm_check_version",
        "ntlm_LsaApInitializePackage",
        "process_run_key Error running cmd",
        "RoGetActivationFactory",
    ]
    static let maxErrorLines = 40
    static let tailLines = 40
    static let maxDigestCharacters = 8000
    /// How many of the newest logs to open. The directory accumulates hundreds of files.
    static let maxLogsExamined = 15
    /// How far before the newest log a log still counts as the same sitting.
    static let sameSessionWindow: TimeInterval = 2 * 3600
    /// GitHub answers a request URI over roughly 8 KB with 414, and percent-encoding a log can
    /// several-fold its length (every newline becomes %0A), so the ENCODED url is what must be
    /// budgeted — not the digest's character count. Someone not signed in to GitHub is sent to
    /// the login page with the whole link as its return address, and that page answers "Whoops,
    /// something went wrong!" once the address passes about 7 KB (a report link of about 5.8 KB),
    /// then drops the address altogether, report and all, past about 6.4 KB. Measured on
    /// 2026-10-01 after a player hit the error page.
    static let maxURLCharacters = 5000
    /// A single launch here has produced a 167 MB log, so never read one whole. The banner and
    /// the effective configuration are written when the game creates its device, early in its
    /// output; the runaway repetition that makes a log enormous always comes later. Kept modest
    /// because `url()` scans up to `maxLogsExamined` of these on the calling thread.
    static let maxHeadBytes = 1 << 20
    static let maxTailBytes = 256 << 10

    /// Wine's services, Windows' tools, store clients and their helpers, which are never the
    /// frozen game, by file name wherever they lie. Besides Steam's and Epic's, the EA app's
    /// (EADesktop.exe, EABackgroundService.exe), Ubisoft Connect's (upc.exe, UplayWebCore.exe),
    /// Battle.net's, Rockstar's (RockstarService.exe, SocialClubHelper.exe) and GOG Galaxy's
    /// (GalaxyClient.exe, GalaxyCommunication.exe). A store client's generic names count by its
    /// folder instead (`storeFolders`). Windows' own folder and Steam's own programs are left out
    /// besides, the folder by its path and Steam's programs by their path and name
    /// (`mayBeTheGame`).
    static let infraExes: Set<String> = [
        "steam.exe", "steamwebhelper.exe", "steamservice.exe", "steamerrorreporter.exe",
        "services.exe", "svchost.exe", "winedevice.exe", "plugplay.exe", "rpcss.exe",
        "explorer.exe", "wineboot.exe", "conhost.exe", "rundll32.exe", "reg.exe",
        "gameoverlayui.exe", "gameoverlayui64.exe", "x86launcher.exe", "cmd.exe",
        "epicgameslauncher.exe", "epicwebhelper.exe", "unrealcefsubprocess.exe",
        "eadesktop.exe", "eabackgroundservice.exe", "upc.exe", "uplaywebcore.exe",
        "battle.net.exe", "battle.net launcher.exe", "rockstarservice.exe", "socialclubhelper.exe",
        "galaxyclient.exe", "galaxycommunication.exe",
    ]

    /// Store clients' own folders, in `SessionWatch.pathForm`, whose programs are never the game:
    /// Rockstar's launcher (Launcher.exe, with RockstarService.exe beside it) and Battle.net's
    /// update agent (Agent.exe, under `C:\ProgramData\Battle.net\Agent`). A game can ship a file
    /// of either name, so these count by the folder alone.
    static let storeFolders = ["/rockstar games/launcher/", "/battle.net/agent/"]

    /// How many words of a command line the program's name is looked for in
    /// (`program(of:wineLoaded:)`).
    static let maxProgramWords = 32

    /// A process as the report weighs it: what ProcessTable read of it, the path it was started by
    /// (`ProcessTable.isWineLoader`), the Wine prefix its environment names, its memory footprint
    /// and its resident memory (`ProcessTable.memory`).
    public typealias LiveProcess = (facts: ProcessFacts, executablePath: String, prefix: String?,
                                    footprintBytes: UInt64, residentBytes: UInt64)

    /// The processes to sample, best first. A candidate is a Wine process (a WINEPREFIX in its
    /// environment) whose program (`program(of:wineLoaded:)`) may be the game (`mayBeTheGame`).
    /// The program counts in whatever form its starter wrote it, because Wine shows the Mac a
    /// process's Windows command line. A game Steam started reads
    /// `C:\Program Files (x86)\Steam\steamapps\common\Game\Game.exe`, one a launcher started
    /// `.\lib\windows-i686\Game.exe`, one a batch file started `Game -windowed`, since cmd starts a
    /// program it found on disk by the command as typed (spawn_external_full_path). Only a program
    /// started by its Mac path shows that path, and a game on an external disk has no drive_c in
    /// it. The rule this replaced kept only lines with drive_c and an .exe, so it missed all of
    /// them (highball#910, a frozen game whose report had no sample). A name without .exe counts
    /// only for a process started by a Wine loader (`ProcessTable.isWineLoader`), which runs a
    /// Windows program. A Mac program Wine started (a shell, mono) carries the prefix too, but its
    /// command line is its own, so it counts only by an .exe as before. A program named by its bare
    /// name that is one of the prefix's Windows files is left out as well (`isWindowsFile`): a
    /// batch file's `ping -n 5 127.0.0.1` takes no sample. The largest memory footprint comes first:
    /// the frozen game holds far more than a crash reporter beside it (crs-handler.exe next to
    /// Spider-Man2.exe), which must not take its sample. The footprint decides and not the
    /// resident size, because a frozen game touches nothing and its pages are compressed first: a
    /// 200 MB stand-in read 960 KB resident and lost first place to a 60 MB crs-video.exe still at
    /// work, while their footprints read 206 MB and 62 MB (measured under memory pressure). The
    /// resident size only breaks a tie. A command line whose first word is one of those tools by
    /// its bare name is left out too, whatever .exe its arguments name (`isWindowsTool`). Pure but
    /// for that look in the Windows folder, so it is tested without processes.
    public static func gameProcesses(among processes: [LiveProcess]) -> [(pid: Int32, exe: String)] {
        processes.compactMap { process -> (pid: Int32, exe: String, footprint: UInt64, resident: UInt64)? in
            guard process.facts.isWine else { return nil }
            let wineLoaded = ProcessTable.isWineLoader(executablePath: process.executablePath)
            // A Windows tool named by its bare name keeps that name, whatever .exe its arguments
            // name (`find Game.exe`, `start Game.exe`), so it is judged before any words join.
            if let first = process.facts.arguments.first, isWindowsTool(first, prefix: process.prefix) { return nil }
            let program = program(of: process.facts.arguments, wineLoaded: wineLoaded)
            guard mayBeTheGame(program, wineLoaded: wineLoaded), !isWindowsFile(program, prefix: process.prefix) else { return nil }
            return (process.facts.pid, SessionWatch.exeName(of: program), process.footprintBytes, process.residentBytes)
        }
        .sorted { a, b in
            if a.footprint != b.footprint { return a.footprint > b.footprint }
            if a.resident != b.resident { return a.resident > b.resident }
            return a.pid < b.pid
        }
        .map { ($0.pid, $0.exe) }
    }

    /// A process's program in `SessionWatch.pathForm`, its quotes dropped, and the `\\?\`, `\\.\` or
    /// `\??\` before a Windows path too (`windowsForm`). A Mac program's is its first word, since its
    /// arguments are its own. So is a Wine-loaded program's when that word is a Mac path, ends in .exe
    /// or is the loader's own name. Wine keeps the Mac arguments a program was started with, its loader
    /// dropped (ntdll's rebuild_argv), and a loader that has not done that yet shows its own command
    /// line (`.../lib/wine/x86_64-unix/wine cmd /c ...` two seconds after the start while a prefix was
    /// made, Wine 11 r35). Otherwise Wine split a Windows command line at its spaces (build_argv), and
    /// the program is the words up to the first one ending in .exe, from `C:\Program`
    /// `Files\...\Game.exe`, `My` `Game.exe` or `.\Game` `Folder\Game.exe` written unquoted. That word
    /// is looked for among the first `maxProgramWords`, up to a switch (`/im`, `-windowed`), which no
    /// path cut at its spaces holds, so `taskkill /im Game.exe` is taskkill. A lone `-` is a word of a
    /// folder name (`Jedi Knight - Jedi Academy`). Without one the program is the first word, a program
    /// started without its .exe.
    static func program(of arguments: [String], wineLoaded: Bool) -> String {
        let words = arguments.prefix(maxProgramWords).map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) }
        guard let first = words.first else { return "" }
        let program = windowsForm(SessionWatch.pathForm(first))
        guard wineLoaded, !program.hasPrefix("/"), !program.hasSuffix(".exe"),
              !ProcessTable.isWineLoader(executablePath: program) else { return program }
        for end in words.indices.dropFirst() {
            let word = words[end]
            if word.hasPrefix("/") || (word.hasPrefix("-") && word != "-") { break }
            if word.lowercased().hasSuffix(".exe") { return windowsForm(SessionWatch.pathForm(words[...end].joined(separator: " "))) }
        }
        return program
    }

    /// A Windows path in `SessionWatch.pathForm` without the `\\?\`, `\\.\` or `\??\` it may be
    /// written with (`/?/c:/...`, `/./c:/...` and `/??/c:/...` in that form), so it reads as the
    /// drive path it names.
    static func windowsForm(_ path: String) -> String {
        for lead in ["/?/", "/./", "/??/"] where path.hasPrefix(lead) { return String(path.dropFirst(lead.count)) }
        return path
    }

    /// Whether a program (`program(of:wineLoaded:)`) may be the game. It is named as an .exe or,
    /// for a Wine-loaded process, by a Windows name without one (`game`, never a Mac path or the
    /// loader's own name), which `SessionWatch.exeName` completes. And it is not in Windows' own
    /// folder (`c:/windows/...`, or `.../drive_c/windows/...` by its Mac path), not in a store
    /// client's folder (`storeFolders`), not one of Steam's own programs, not one of Windows'
    /// programs started by its bare name, and not in `infraExes`.
    static func mayBeTheGame(_ program: String, wineLoaded: Bool) -> Bool {
        let named = program.hasSuffix(".exe")
            || (wineLoaded && !program.isEmpty && !program.hasPrefix("/") && !ProcessTable.isWineLoader(executablePath: program))
        guard named, !infraExes.contains(SessionWatch.exeName(of: program)) else { return false }
        if program.range(of: "^[a-z]:/windows/|/drive_c/windows/", options: .regularExpression) != nil { return false }
        if storeFolders.contains(where: { program.contains($0) }) { return false }
        if SessionWatch.isSteamProgram(program) || SessionWatch.isWindowsProgram(program) { return false }
        // Steam's own folder by its Mac path, which SessionWatch.isSteamProgram reads only in its
        // Windows form.
        let inSteam = ["/drive_c/program files (x86)/steam/", "/drive_c/program files/steam/"].contains { program.contains($0) }
        return !inSteam || program.contains("/steamapps/")
    }

    /// Whether a command line's first word names one of Windows' or Wine's own tools, or a store
    /// client's program, by its bare name: a Windows program (`SessionWatch.isWindowsProgram`), a
    /// name in `infraExes` or a file of the prefix's Windows folder (`isWindowsFile`). Then the
    /// process is that program, and the words after it are its own arguments
    /// (`icacls Game.exe /grant ...`).
    static func isWindowsTool(_ word: String, prefix: String?) -> Bool {
        let bare = windowsForm(SessionWatch.pathForm(word.trimmingCharacters(in: CharacterSet(charactersIn: "\""))))
        guard !bare.isEmpty, !bare.contains("/") else { return false }
        return SessionWatch.isWindowsProgram(bare) || infraExes.contains(SessionWatch.exeName(of: bare))
            || isWindowsFile(bare, prefix: prefix)
    }

    /// Whether a program named by its bare name, no folder, is a file of the prefix's Windows
    /// folder: system32, syswow64 or the Windows folder itself. A batch file starts Windows' tools
    /// that way (`ping -n 150 127.0.0.1` from `cmd /c`, measured on Wine 11 r35), and a game's file
    /// is not there. At most three stats, and only for a bare name.
    static func isWindowsFile(_ program: String, prefix: String?) -> Bool {
        guard let prefix, !prefix.isEmpty, !program.isEmpty, !program.contains("/") else { return false }
        let name = SessionWatch.exeName(of: program)
        return ["drive_c/windows/system32", "drive_c/windows/syswow64", "drive_c/windows"].contains {
            FileManager.default.fileExists(atPath: "\(prefix)/\($0)/\(name)")
        }
    }

    /// Every process of the Mac whose command line this user can read, ours left out, as
    /// `gameProcesses(among:)` weighs it. Only a Wine process can be a candidate, so only its
    /// memory is read.
    static func liveProcesses() -> [LiveProcess] {
        let me = getpid()
        return ProcessTable.allPIDs().compactMap { pid -> LiveProcess? in
            guard pid != me, let read = ProcessTable.commandLineAndEnvironment(of: pid) else { return nil }
            let prefix = read.environment["WINEPREFIX"].flatMap { $0.isEmpty ? nil : $0 }
            let facts = ProcessFacts(pid: pid, arguments: read.arguments, workingDirectory: nil, isWine: prefix != nil)
            let memory = facts.isWine ? ProcessTable.memory(of: pid) : nil
            return (facts, read.executablePath, prefix, memory?.footprint ?? 0, memory?.resident ?? 0)
        }
    }

    /// The issue #21 lesson, made permanent: a frozen game produces no crash, no exit and no
    /// fresh log lines, so a report filed DURING the freeze used to contain nothing at all —
    /// five diagnostic rounds to learn where one stack trace would have answered it. Now the
    /// report button samples the live game (macOS `sample`, 5 s), the two likeliest Wine
    /// processes (`gameProcesses(among:)`), into the logs directory, and the digest names the
    /// files so the user attaches them. That takes seconds, so the app builds a report off the
    /// main thread and one at a time (ProblemReport).
    static func sampleRunningGames(paths: HighballPaths) -> [String] {
        var written: [String] = []
        let end = Date().addingTimeInterval(samplesDeadline)
        for (pid, exe) in gameProcesses(among: liveProcesses()).prefix(2) {
            let left = min(sampleDeadline, end.timeIntervalSinceNow)
            guard left > 0 else { break }
            let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "")
            let file = paths.logs.appending(path: "\(stamp)-sample-\(exe).txt")
            if sample(pid: pid, into: file, deadline: left) { written.append(file.lastPathComponent) }
        }
        return written
    }

    /// How long one `sample` may take, its 5 s of sampling and the symbol lookup after it, before
    /// it is stopped, and how long both may take together (`sampleRunningGames`).
    static let sampleDeadline: TimeInterval = 60
    static let samplesDeadline: TimeInterval = 75

    /// Samples a process for 5 s into a file, and whether that worked. A sample still running
    /// after `sampleDeadline` is stopped and counts as failed, so the report button, which takes
    /// no second click while a report is being built, never waits on one forever.
    static func sample(pid: Int32, into file: URL, deadline: TimeInterval = sampleDeadline,
                       tool: String = "/usr/bin/sample") -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = [String(pid), "5", "-f", file.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        let end = Date().addingTimeInterval(deadline)
        while process.isRunning, Date() < end { usleep(100_000) }
        guard !process.isRunning else {
            // sample ends at once on SIGTERM. One stuck in the kernel is left behind after a few
            // seconds rather than waited for.
            process.terminate()
            let gone = Date().addingTimeInterval(5)
            while process.isRunning, Date() < gone { usleep(100_000) }
            return false
        }
        return process.terminationStatus == 0
    }

    /// Where a launch can leave a log: Highball's own directory, plus the per-process files DXVK
    /// writes inside each bottle (DXVK_LOG_PATH, set in `Bottle.environment`). The DXVK files
    /// matter because they survive the one case Highball cannot otherwise observe — a game
    /// started by a launcher client that Highball did not spawn.
    static func logDirectories(_ paths: HighballPaths) -> [URL] {
        var dirs = [paths.logs]
        let bottles = (try? BottleStore.entries(of: paths.bottles)) ?? []
        dirs += bottles.map { $0.appending(path: "drive_c/highball/logs") }
        return dirs.filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Head and tail of a log, bounded. A gap marker records what was skipped so nobody reads
    /// the result as complete.
    static func boundedText(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: 0)
        guard size > UInt64(maxHeadBytes + maxTailBytes) else {
            return (try? handle.readToEnd()).map { String(decoding: $0, as: UTF8.self) }
        }
        let head = (try? handle.read(upToCount: maxHeadBytes)) ?? Data()
        try? handle.seek(toOffset: size - UInt64(maxTailBytes))
        let tail = (try? handle.readToEnd()) ?? Data()
        let skipped = size - UInt64(maxHeadBytes) - UInt64(maxTailBytes)
        return String(decoding: head, as: UTF8.self)
            + "\n… \(skipped) bytes not scanned …\n"
            + String(decoding: tail, as: UTF8.self)
    }

    /// Condenses a wine log to the lines triage actually reads: the launch header and exit
    /// footer, the first sighting of each graphics-backend marker (with the indented block that
    /// follows a configuration dump), the errors, and the tail. Runs of an identical line
    /// collapse to one `(xN)`.
    ///
    /// A blind `suffix(30)` — what this replaced — is structurally useless on a wine log: the
    /// end is always MoltenVK warning spam, while the block naming the backend sits thousands of
    /// lines earlier (line 6547 of 8185 in the issue #21 logs).
    public static func digest(_ text: String) -> String {
        // Redacted before anything is clipped: a line cut at 300 characters could otherwise end
        // inside the account name, and a partial name matches neither form.
        let lines = redactHome(text).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard !lines.isEmpty else { return "" }
        var keep = Set<Int>()
        var note: [Int: String] = [:]
        // The "# …" launch header and the "# exit=" footer.
        for (i, line) in lines.enumerated() where line.hasPrefix("#") { keep.insert(i) }
        for marker in backendMarkers + contextMarkers {
            guard let i = lines.firstIndex(where: { $0.contains(marker) }) else { continue }
            keep.insert(i)
            // The indented report that follows a configuration dump.
            var j = i + 1
            while j < lines.count, lines[j].hasPrefix("info:    ") { keep.insert(j); j += 1 }
        }
        // Errors: benign startup noise dropped, the rest deduplicated across the whole log so a
        // failure repeated 740 times costs one line and still reports its true count.
        var firstIndex: [String: Int] = [:]
        var occurrences: [String: Int] = [:]
        var order: [String] = []
        var errorKey: [Int: String] = [:]
        for (i, line) in lines.enumerated()
        where errorMarkers.contains(where: line.contains) && !benignMarkers.contains(where: line.contains) {
            let key = normalizedError(line)
            errorKey[i] = key
            if firstIndex[key] == nil { firstIndex[key] = i; order.append(key) }
            occurrences[key, default: 0] += 1
        }
        for key in order.prefix(maxErrorLines) {
            guard let i = firstIndex[key] else { continue }
            keep.insert(i)
            if let n = occurrences[key], n > 1 { note[i] = "(x\(n))" }
        }
        // The tail: where a crash lands, and where a freeze simply stops. An error already
        // represented above is skipped here, so one failure can never appear twice carrying two
        // different counts.
        for i in max(0, lines.count - tailLines)..<lines.count {
            if let key = errorKey[i], firstIndex[key] != i { continue }
            keep.insert(i)
        }

        var out: [String] = []
        var previous = -1
        var repeats = 0
        func collapse() {
            if repeats > 1, !out.isEmpty { out[out.count - 1] += "  (x\(repeats))" }
            repeats = 0
        }
        for i in keep.sorted() {
            let rendered = note[i].map { "\(clip(lines[i]))  \($0)" } ?? clip(lines[i])
            if i == previous + 1, repeats > 0, rendered == out.last { repeats += 1; previous = i; continue }
            collapse()
            if previous >= 0, i > previous + 1 { out.append("… \(i - previous - 1) lines …") }
            out.append(rendered)
            repeats = 1
            previous = i
        }
        collapse()
        return trim(out)
    }

    /// Longest single line kept. Bounds the digest and, not incidentally, stops a very long opaque
    /// value — a launcher URL carrying an auth token, which real Epic logs here do contain — from
    /// being pasted whole into a public GitHub issue.
    static let maxLineCharacters = 300
    static func clip(_ line: String) -> String {
        guard line.count > maxLineCharacters else { return line }
        return line.prefix(maxLineCharacters) + "… (+\(line.count - maxLineCharacters) chars)"
    }

    /// Joins the kept lines, and if they exceed the budget keeps BOTH ENDS: the head carries the
    /// launch header, the backend banner and the effective configuration; the tail carries how the
    /// run ended. A plain `suffix` would drop exactly the head — the content this function exists
    /// to preserve — and keep the MoltenVK spam, reinstating the failure it was written to fix.
    static func trim(_ lines: [String], budget: Int = maxDigestCharacters) -> String {
        let whole = lines.joined(separator: "\n")
        guard whole.count > budget else { return whole }
        let headBudget = budget * 2 / 3
        var head: [String] = [], used = 0
        for line in lines {
            if used + line.count + 1 > headBudget, !head.isEmpty { break }
            head.append(line); used += line.count + 1
        }
        var tail: [String] = [], tailUsed = 0
        for line in lines[head.count...].reversed() {
            if used + tailUsed + line.count + 1 > budget { break }
            tail.append(line); tailUsed += line.count + 1
        }
        let dropped = lines.count - head.count - tail.count
        guard dropped > 0 else { return whole }
        return (head + ["… \(dropped) digest lines dropped …"] + tail.reversed()).joined(separator: "\n")
    }

    /// Replaces the user's home directory with `~`, and the account name with `~` in Windows-form
    /// paths. Wine command lines and DLL search paths are absolute, so they carry the account name
    /// into a public issue for no diagnostic gain. The home is also seen through Wine's Z: drive
    /// (`Z:\Users\<name>\Library\…`, as the launch header prints HB_D3D12_REAL), with doubled
    /// backslashes inside Wine's `L"…"` strings, and Wine names the Windows profile folder after
    /// the account (`C:\users\<name>\AppData\…`). Only the Unix form was replaced, so a report put
    /// a player's account name in a public issue (highball#978).
    static func redactHome(_ text: String) -> String {
        redactHome(text, home: NSHomeDirectory(), userName: NSUserName())
    }

    /// `redactHome` with the home and the account name given, for tests. The name is replaced only
    /// as a whole path segment right after a `Users` segment, never as plain text: another report
    /// came from an account named "or", and a text replace would have eaten every "or" and "for"
    /// in the log. Only the name becomes `~`, so the rest of the path still reads
    /// (`Z:\Users\~\Library\…`).
    static func redactHome(_ text: String, home: String, userName: String) -> String {
        var out = home.count > 1 ? text.replacingOccurrences(of: home, with: "~") : text
        let names = accountNames(home: home, userName: userName)
        guard !names.isEmpty else { return out }
        // One to four backslashes or slashes, after any drive letter or none, "Users", the same
        // separator again, then the name. No letter, digit, dot, underscore or hyphen may follow
        // the name, so Users\or never matches inside Users\oracle or Users\or.old. Slashes count
        // too: a launch header prints a program under Wine's profile folder as
        // `…/drive_c/users/<name>/AppData/…`, and Windows programs write `C:/users/<name>/…`.
        // Four backslashes are a path escaped twice, a JSON string inside JSON (the review of 0.10.33).
        let alternatives = names.sorted { $0.count > $1.count }.map(NSRegularExpression.escapedPattern(for:))
        let pattern = #"(([\\/]{1,4})users\2)(?:"# + alternatives.joined(separator: "|") + #")(?![\p{L}\p{N}._-])"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return out }
        out = regex.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "$1~")
        return out
    }

    /// The account's name as Windows paths carry it: the home folder's own name, and the login
    /// name when it differs. Empty when neither names anything.
    static func accountNames(home: String, userName: String) -> [String] {
        var names: [String] = []
        for candidate in [(home as NSString).lastPathComponent, userName] {
            let name = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !name.contains("/"), name != "~",
                  !names.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) else { continue }
            names.append(name)
        }
        return names
    }

    /// An error line stripped of what varies between otherwise identical occurrences: Wine's
    /// per-thread id prefix and any hex addresses. Without this, the same failure on eight
    /// threads reads as eight different problems.
    static func normalizedError(_ line: String) -> String {
        var text = line
        if let colon = text.firstIndex(of: ":"), text.distance(from: text.startIndex, to: colon) == 4,
           text[text.startIndex..<colon].allSatisfy(\.isHexDigit) {
            text = String(text[text.index(after: colon)...])
        }
        return text.replacingOccurrences(of: "0x[0-9a-fA-F]+", with: "0x…", options: .regularExpression)
    }

    /// The log most likely to explain what went wrong: the newest one that actually recorded a
    /// graphics backend, falling back to the newest of all.
    static func mostInformativeLog(in directories: [URL]) -> (url: URL, text: String)? {
        let key: Set<URLResourceKey> = [.contentModificationDateKey]
        var logs: [URL] = []
        for dir in directories {
            let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: Array(key))) ?? []
            logs += files.filter { $0.pathExtension == "log" }
        }
        let modified: (URL) -> Date = {
            (try? $0.resourceValues(forKeys: key))?.contentModificationDate ?? .distantPast
        }
        // The app's own chores (a registry write, Steam's shutdown, winecfg) never show a game
        // failing, yet they are written after every launch setting change, so they were often the
        // newest file: three reports came with a keyboard-mapping registry write attached and
        // nothing else (highball#184, #135, #235). They are left out before the newest are taken,
        // so they cannot crowd the game's own log out either.
        let newestFirst = logs.filter { !isChore($0) }.sorted { modified($0) > modified($1) }.prefix(maxLogsExamined)
        // A wineboot log is the prefix booting, and it ends before the game starts, so it can
        // never show a game failing. It nonetheless matches a backend marker, because wineboot
        // creates a d3d adapter and Wine shouts `wined3d_adapter_create` while doing it — so the
        // marker test alone ranked it "informative". In issue #21 the reporter sent one twice,
        // both times chosen by this picker, and each round cost days. Repair runs wineboot, so it
        // is also the log most likely to be the newest one after someone follows fix instructions.
        let isPrefixBoot: (URL) -> Bool = { $0.lastPathComponent.hasSuffix("-wineboot.log") }
        // A log that recorded a backend wins over newer ones only from the same sitting. A Forza
        // Horizon 6 report came with a log from the evening before, written on another engine
        // revision, because the two newest logs (Steam launches on the new one) had no backend
        // line (highball#645).
        let sessionStart = newestFirst.first.map { modified($0).addingTimeInterval(-sameSessionWindow) } ?? .distantPast
        var fallback: (url: URL, text: String)?
        var bootFallback: (url: URL, text: String)?
        for url in newestFirst {
            guard let text = boundedText(of: url) else { continue }
            if isPrefixBoot(url) {
                if bootFallback == nil { bootFallback = (url, text) }
                continue
            }
            if backendMarkers.contains(where: text.contains), modified(url) >= sessionStart { return (url, text) }
            if fallback == nil { fallback = (url, text) }
        }
        // Only when it is genuinely the only thing on disk — a bottle that has never run anything.
        return fallback ?? bootFallback
    }

    /// A log of the app's own housekeeping, by the label in its name: `<stamp>-<bottle>-reg.log`,
    /// numbered `-reg-2.log` when two land in the same second. Pure, so it is tested by name.
    static func isChore(_ url: URL) -> Bool {
        var name = url.deletingPathExtension().lastPathComponent
        if let dash = name.lastIndex(of: "-"), Int(name[name.index(after: dash)...]) != nil { name = String(name[..<dash]) }
        return ["-reg", "-steam-shutdown", "-winecfg"].contains { name.hasSuffix($0) }
    }

    /// `samplingLiveGames: false` skips the live-process sample (tests, and callers that must not
    /// block for the seconds the samples take, `sampleRunningGames`). `now` is the report's time,
    /// which the Steam section prints (`steamLaunchSection`), given so tests can fix it.
    public static func url(version: String, paths: HighballPaths = HighballPaths(), samplingLiveGames: Bool = true,
                           now: Date = Date()) -> URL {
        let chip = Machine.chip()
        let macos = Machine.macOSVersion()
        var logDigest = ""
        // A game frozen right now is the one moment its stack is capturable — grab it first.
        let samples = samplingLiveGames ? sampleRunningGames(paths: paths) : []
        if !samples.isEmpty {
            logDigest += "Live game sampled during this report — PLEASE ATTACH from ~/Library/Application Support/Highball/logs/:\n"
                + samples.map { "  \($0)" }.joined(separator: "\n") + "\n\n"
        }
        // Kept whole while `logField` shrinks the digest, and small enough to leave it room.
        var steamLaunches = ""
        if let found = mostInformativeLog(in: logDirectories(paths)) {
            // Name the full file too: the digest is a summary, and triage may want the original.
            logDigest += "\(redactHome(found.url.path)):\n\(digest(found.text))"
            if let section = steamLaunchSection(forLog: found.text, reportedAt: SteamGameAction.stamp(at: now)) {
                steamLaunches = "\n\n" + section
            }
        }
        func url(log: String) -> URL {
            var comps = URLComponents(string: "https://github.com/gauthierpiarrette/highball/issues/new")!
            comps.queryItems = [
                URLQueryItem(name: "template", value: "bug.yml"),
                URLQueryItem(name: "chip", value: "\(chip), macOS \(macos)"),
                URLQueryItem(name: "version", value: version),
                URLQueryItem(name: "log", value: log),
            ]
            return comps.url!
        }
        return url(log: logField(digest: logDigest, kept: steamLaunches) { url(log: $0).absoluteString.count <= maxURLCharacters })
    }

    /// The issue's log field: `digest` shrunk from the middle until `fits` takes the field, as
    /// `trim` does, then `kept` whole after it. The digest's head holds the launch header and the
    /// configuration, its tail how the run ended. Cutting the tail here lost the crash from reports
    /// whose digest was long (highball#618, cut 50 repeats before the end). `kept` is Steam's
    /// record of its launches, which no cut may touch (highball#998).
    static func logField(digest: String, kept: String, fits: (String) -> Bool) -> String {
        var digest = digest
        while !fits(digest + kept), digest.count > 400 { digest = shortened(digest) }
        return digest + kept
    }

    // MARK: - Steam's launches

    /// A game launched through a Steam client that is already running writes its output into the
    /// log of the launch that started the client. That log's header names the client's launch
    /// (`steam.exe -silent -applaunch 22380`, Fallout New Vegas), not the game that failed, so
    /// twice a report's log looked like another game's and said nothing of where Steam stopped
    /// the launch (highball#749, highball#998). Steam records each launch's steps in its own
    /// console log, and a few lines of it say which game Steam was launching and how far it got.
    static let maxSteamLaunches = 3
    static let maxSteamSteps = 12
    /// The section is kept whole while the digest shrinks (`logField`), so it must leave the digest
    /// room under `maxURLCharacters`, and it is measured as the URL carries it (`queryLength`). A
    /// space takes three characters there, and a letter outside ASCII six to twelve, so a budget
    /// counted in characters let a section in another script take several times its room. Built
    /// after each of the 312 launch ends in a real Steam's two console logs, three launches whole
    /// with the title and its report time took 989 at the median and 1119 at most, and 6 of them
    /// went past 1050 (2026-12-26). Those lose their oldest launch's earliest steps first.
    static let maxSteamSectionEncodedCharacters = 1050

    /// The section for a report whose log is a Steam launch, read from that Steam's
    /// `logs/console_log.txt`, its last `maxBytes`. Nil for any other log, and when Steam's log is
    /// missing or holds no launch. Steam moves console_log.txt to console_log.previous.txt from
    /// time to time, even in the middle of a launch (a CloverPit Demo launch wrote its steps up to
    /// DelayLaunch in the old file and the rest in the new one, 2026-09-29). So when the new file is
    /// read whole and holds fewer than `maxSteamLaunches` launches, the old file's tail goes before
    /// it, joined before the launches are told apart, and a launch split between them reads as one.
    /// A new file read only in part keeps its older launches, and maybe a client start, in the part
    /// not read, so the old file is left out then. `reportedAt` goes to the title as
    /// `steamLaunchSection(consoleLog:files:reportedAt:)` says.
    static func steamLaunchSection(forLog text: String, reportedAt: String, maxBytes: Int = maxTailBytes) -> String? {
        guard let steam = steamFolder(launchedBy: text) else { return nil }
        let logs = steam.appending(path: "logs")
        guard let current = tail(of: logs.appending(path: "console_log.txt"), maxBytes: maxBytes) else { return nil }
        if current.isWhole, SteamGameAction.launches(lines: lines(current.text)).count < maxSteamLaunches,
           let previous = tail(of: logs.appending(path: "console_log.previous.txt"), maxBytes: maxBytes) {
            return steamLaunchSection(consoleLog: previous.text + "\n" + current.text,
                                      files: "console_log.previous.txt and console_log.txt", reportedAt: reportedAt)
        }
        return steamLaunchSection(consoleLog: current.text, reportedAt: reportedAt)
    }

    /// The Steam folder of a log whose `# wine ` header line names Steam's own steam.exe, in any
    /// letter case, nil for any other log. The header joins the command's words with spaces and the
    /// path has spaces of its own (`Program Files (x86)`, a volume named `Game Disk`), so the
    /// program is everything up to the first word that ends in .exe.
    static func steamFolder(launchedBy text: String) -> URL? {
        let lead = "# wine "
        // The header opens the log, and a log can be over a megabyte.
        guard let header = text.prefix(16 << 10).split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix(lead) }) else { return nil }
        let command = header.dropFirst(lead.count)
        var from = command.startIndex
        while let exe = command.range(of: ".exe", options: .caseInsensitive, range: from..<command.endIndex) {
            guard exe.upperBound == command.endIndex || command[exe.upperBound].isWhitespace else {
                from = exe.upperBound
                continue
            }
            let program = String(command[..<exe.upperBound])
            guard program.hasPrefix("/"), program.lowercased().hasSuffix("/steam/steam.exe") else { return nil }
            return URL(fileURLWithPath: program).deletingLastPathComponent()
        }
        return nil
    }

    /// The last `maxBytes` of a file at most, the line cut at the start left out, and whether the
    /// file was read whole. Steam's console log grows for as long as the client keeps it, to many
    /// MB, and only its newest launches matter here.
    static func tail(of url: URL, maxBytes: Int = maxTailBytes) -> (text: String, isWhole: Bool)? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let cut = size > UInt64(maxBytes)
        try? handle.seek(toOffset: cut ? size - UInt64(maxBytes) : 0)
        let text = String(decoding: (try? handle.readToEnd()) ?? Data(), as: UTF8.self)
        guard cut else { return (text, true) }
        guard let newline = text.firstIndex(where: \.isNewline) else { return ("", false) }
        return (String(text[text.index(after: newline)...]), false)
    }

    /// Split on isNewline, never on "\n": Steam's log is CRLF, and Swift reads CRLF as one Character.
    private static func lines(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline).map(String.init)
    }

    /// The length `text` takes as a value in the report URL's query, encoded as `url` encodes it.
    static func queryLength(_ text: String) -> Int {
        var comps = URLComponents()
        comps.queryItems = [URLQueryItem(name: "", value: text)]
        // The query reads "=" and then the value.
        return (comps.percentEncodedQuery?.count ?? 1) - 1
    }

    /// Steam's newest launches as a report prints them: a title naming the `files` read and the
    /// report's time, then one line per launch, newest last, at most `maxSteamLaunches` of them in
    /// `maxSteamSectionEncodedCharacters`. The newest launch gets the room first, since it is the
    /// one most likely to have failed. Redacted before any line is cut, as `digest` is. Nil when
    /// the log holds no GameAction line.
    ///
    /// A launch that ends on a wait nobody answered ends its line with the time Steam reached the
    /// wait, which reads the same whether the report came a second later or an hour later. So the
    /// title gives `reportedAt`, the report's local time in Steam's own format
    /// (`SteamGameAction.stamp(at:in:)`). Steam's stamps carry no zone, so the issue's own time on
    /// GitHub cannot be set against them, and this one can (highball#998).
    static func steamLaunchSection(consoleLog text: String, files: String = "console_log.txt", reportedAt: String) -> String? {
        let launches = SteamGameAction.launches(lines: lines(redactHome(text))).suffix(maxSteamLaunches)
        guard !launches.isEmpty else { return nil }
        let title = "Steam's newest launches (Steam/logs/\(files)), report at \(reportedAt):"
        var shown: [String] = []
        for launch in launches.reversed() {
            let line = SteamGameAction.summary(launch, maxSteps: maxSteamSteps) {
                queryLength(([title, $0] + shown).joined(separator: "\n")) <= maxSteamSectionEncodedCharacters
            }
            guard let line else { break }
            shown.insert(line, at: 0)
        }
        return ([title] + shown).joined(separator: "\n")
    }

    /// `text` at about three quarters of its length, both ends kept. Always shorter, so the caller's
    /// loop ends: a text of a few long lines `trim` can't cut between loses its end instead.
    static func shortened(_ text: String) -> String {
        let budget = text.count * 3 / 4
        let cut = trim(text.components(separatedBy: "\n"), budget: budget)
        return cut.count < text.count ? cut : String(text.prefix(budget))
    }
}
