import Foundation

/// A game that is running right now, detected from its processes rather than from an awaited
/// launch. Steam games are started through a client that outlives them, so the launch call
/// returning says nothing about the game; the process markers do (UX plan, Phase 0.6).
public struct GameSession: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let title: String
    public let bottleName: String
    public let appid: Int?
    /// Substrings of the game's command line, in both path styles Wine reports.
    public let markers: [String]
    /// Substrings of processes that carry a marker without being the game: a Battle.net game's
    /// launcher sits in the game's folder and exits once Battle.net has the request.
    public let excluding: [String]
    /// The game's install folder, as written and as its links resolve (SessionWatch.folders): a
    /// Wine process of the environment working in it is the game's when it names a program of the
    /// folder by a relative path, one with no folder on its command line (SessionWatch.isGameProcess).
    public let folders: [String]
    public var rule: GameProcessRule { GameProcessRule(markers: markers, excluding: excluding, folders: folders) }
    public let started: Date
    /// The renderer the launch used, for the post-play report.
    public let renderer: String?
    /// The row's start notice (GameDBEntry.startNotice) and how long it stays.
    public let startNotice: String?
    public let startNoticeMinutes: Int
    public let libraryID: String?
    public init(id: UUID = UUID(), title: String, bottleName: String, appid: Int?, markers: [String], excluding: [String] = [],
                folders: [String] = [], started: Date = Date(), renderer: String? = nil,
                libraryID: String? = nil, startNotice: String? = nil, startNoticeMinutes: Int? = nil) {
        self.id = id; self.title = title; self.bottleName = bottleName; self.appid = appid; self.markers = markers
        self.excluding = excluding; self.folders = folders; self.started = started
        self.renderer = renderer; self.libraryID = libraryID
        self.startNotice = startNotice.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        self.startNoticeMinutes = startNoticeMinutes ?? 15
    }

    /// A session following the processes `rule` picks out: the rule its launch waited with
    /// (GameWatch), so the session knows the game's folder whenever the wait did.
    public init(id: UUID = UUID(), title: String, bottleName: String, appid: Int?, rule: GameProcessRule,
                started: Date = Date(), renderer: String? = nil,
                libraryID: String? = nil, startNotice: String? = nil, startNoticeMinutes: Int? = nil) {
        self.init(id: id, title: title, bottleName: bottleName, appid: appid, markers: rule.markers, excluding: rule.excluding,
                  folders: rule.folders, started: started, renderer: renderer,
                  libraryID: libraryID, startNotice: startNotice, startNoticeMinutes: startNoticeMinutes)
    }

    /// The start notice to show at `now`, nil without one or once its time is over.
    public func notice(at now: Date) -> String? {
        guard let startNotice, now.timeIntervalSince(started) < Double(startNoticeMinutes) * 60 else { return nil }
        return startNotice
    }
}

/// What a finished session leaves behind: the post-play prompt and the funnel's last event
/// read this (UX plan §3.4, 0.6). Appended to `logs/sessions.jsonl`.
public struct SessionRecord: Codable, Sendable, Equatable {
    public var title: String
    public var bottle: String
    public var appid: Int?
    public var started: Date
    public var ended: Date
    public var seconds: Int { Int(ended.timeIntervalSince(started)) }
    /// "ended" when the game went away on its own, "stopped" when Highball ended it.
    public var reason: String
    public var renderer: String?
    public init(title: String, bottle: String, appid: Int?, started: Date, ended: Date, reason: String, renderer: String? = nil) {
        self.title = title; self.bottle = bottle; self.appid = appid; self.started = started; self.ended = ended; self.reason = reason
        self.renderer = renderer
    }
}

/// Which processes are a game's: what its command line carries, what it must not carry, and the
/// folder it is installed in.
public struct GameProcessRule: Sendable, Equatable {
    /// Substrings of the game's command line (GameSession.markers).
    public var markers: [String]
    /// Substrings of processes that carry a marker without being the game.
    public var excluding: [String]
    /// The install folder, as written and as its links resolve (SessionWatch.folders). Empty
    /// when the store names none, and the command line then decides alone.
    public var folders: [String]

    public init(markers: [String], excluding: [String] = [], folders: [String] = []) {
        self.markers = markers; self.excluding = excluding; self.folders = folders
    }
}

/// Following one game from look to look, for a launch's wait, its session and `highball verify`
/// alike: the rule, the environment whose processes count by the folder they work in, and the
/// program names learned on the way (SessionWatch.programNames).
public struct GameWatch: Sendable {
    public let rule: GameProcessRule
    /// The environment a look reads the processes of. Nil when the rule names no folder: the
    /// command line then decides alone, and `ps` is all a look needs.
    public let prefix: URL?
    public private(set) var names: Set<String> = []

    public init(rule: GameProcessRule, prefix: URL?) {
        self.rule = rule
        self.prefix = rule.folders.isEmpty ? nil : prefix
    }

    public init(_ session: GameSession, prefix: URL?) {
        self.init(rule: session.rule, prefix: prefix)
    }

    /// Reads the processes. Runs `ps`, so never on the main thread.
    public func look() -> SessionWatch.Sighting {
        SessionWatch.Sighting(ps: SessionWatch.currentProcessList(), processes: prefix.map { ProcessTable.facts(ofPrefix: $0) } ?? [])
    }

    /// Whether the game runs in what a look saw, with the names learned so far.
    public func runs(in seen: SessionWatch.Sighting) -> Bool {
        SessionWatch.isRunning(rule, names: names, ps: seen.ps, processes: seen.processes)
    }

    /// Learns the game's program names from what a look saw.
    public mutating func learn(from seen: SessionWatch.Sighting) {
        names.formUnion(SessionWatch.programNames(rule, ps: seen.ps))
        names.formUnion(SessionWatch.programNames(rule, among: seen.processes))
    }

    /// Learns from what a look saw, then tells whether the game runs in it.
    public mutating func sees(_ seen: SessionWatch.Sighting) -> Bool {
        learn(from: seen)
        return runs(in: seen)
    }
}

public enum SessionWatch {
    /// The markers a Steam game's processes carry: its install folder under steamapps/common,
    /// in the Unix and the Windows spelling Wine uses in command lines. None without a folder
    /// name: once repeated separators count as one, "steamapps/common//" would be every game.
    public static func markers(installdir: String) -> [String] {
        guard !installdir.trimmingCharacters(in: .whitespaces).isEmpty else { return [] }
        return ["steamapps/common/\(installdir)/", "steamapps\\common\\\(installdir)\\"]
    }

    /// The marker of a program launched by path (a pin, an Epic game): its file name, which
    /// its Wine process carries in its command line whatever the separators. A file name counts
    /// only as a whole name outside Windows' own folder (`carries`), so a program that lies in that
    /// folder (a pin to C:\windows\regedit.exe) is marked by its path from the drive's root instead,
    /// in both spellings. Wine shows a program in `ps` as its starter named it: a pin starts by its
    /// Mac path (`/.../drive_c/windows/system32/ping.exe`, measured on Wine 11 r35), a program
    /// behind a link by its Windows one.
    public static func markers(executable: URL) -> [String] {
        let parts = executable.pathComponents
        if let drive = parts.lastIndex(of: "drive_c"), drive + 2 < parts.count, parts[drive + 1].lowercased() == "windows" {
            let inDrive = parts[(drive + 1)...]
            return ["\\" + inDrive.joined(separator: "\\"), "drive_c/" + inDrive.joined(separator: "/")]
        }
        return [executable.lastPathComponent]
    }

    /// The forms of an install folder a process's working directory can take: as written, and
    /// as the kernel reports a directory, every link resolved (a library on an external disk
    /// behind a drive letter, a game folder linked from another environment). Reads the disk,
    /// so not on the main thread.
    public static func folders(_ installFolder: URL?) -> [String] {
        guard let installFolder else { return [] }
        let written = installFolder.path
        guard let real = Darwin.realpath(written, nil) else { return [written] }
        defer { free(real) }
        let resolved = String(cString: real)
        return resolved == written ? [written] : [written, resolved]
    }

    /// Text as the rules compare it: lowercased, a run of `\` or of `/` as one. Windows paths
    /// ignore case, and the Ren'Py 6.99 to 7.3 launcher starts its game with every backslash
    /// doubled (renpy-deps windows/launch/launch.c quote(), kept by Wine's build_argv), so the
    /// game's line read `steamapps\\common\\Synergia Demo\\` and no marker matched (highball#879).
    /// Comparison keeps Unicode canonical equivalence, so an accent written either way matches.
    public static func normalized(_ text: some StringProtocol) -> String {
        let lower = text.lowercased()
        var bytes: [UInt8] = []
        bytes.reserveCapacity(lower.utf8.count)
        var previous: UInt8 = 0
        for byte in lower.utf8 {
            if (byte == 0x5C || byte == 0x2F) && byte == previous { continue }
            bytes.append(byte); previous = byte
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func normalized(_ texts: [String]) -> [String] {
        texts.map { normalized($0) }.filter { !$0.isEmpty }
    }

    /// A path as the folder rules compare it: normalized, every separator a `/`, no `/` at the end.
    static func pathForm(_ text: some StringProtocol) -> String {
        var path = normalized(text.replacingOccurrences(of: "\\", with: "/"))
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path
    }

    /// Whether a marker holds a path separator: a folder or a path, which counts anywhere on a
    /// line. A marker without one is a file name (`carriesName`).
    static func isPathMarker(_ marker: some StringProtocol) -> Bool {
        marker.contains("/") || marker.contains("\\")
    }

    /// Whether a marker is a folder (`steamapps/common/Foo/`, a Battle.net game's folder): it ends
    /// in a separator. A path marker that does not names one program (`markers(executable:)`).
    static func isFolderMarker(_ marker: some StringProtocol) -> Bool {
        marker.hasSuffix("/") || marker.hasSuffix("\\")
    }

    /// Whether normalized text carries a normalized marker: a path marker anywhere, a file name only
    /// as a whole name (`carriesName`).
    static func carries(_ text: some StringProtocol, _ marker: String) -> Bool {
        isPathMarker(marker) ? text.contains(marker) : carriesName(text, marker)
    }

    /// What a program's file name follows on a command line: a line's start, a space, a path
    /// separator, a quote or a drive's colon.
    private static let nameStarts: Set<Character> = [" ", "\t", "\n", "\\", "/", "\"", ":"]

    /// Whether a file name (a pin's or an Epic game's executable, GOG's list of every .exe in the
    /// folder, a learned program name) stands in normalized text as a whole name, after one of
    /// `nameStarts`, and not in Windows' own folder. As plain substrings, `Play.exe` matched
    /// plugplay.exe, `Device.exe` winedevice.exe, `Host.exe` svchost.exe and conhost.exe, and
    /// `Launcher.exe` Steam's x86launcher.exe and EpicGamesLauncher.exe. `Services.exe` and
    /// `Explorer.exe` are whole names of Wine's own programs in C:\windows\system32. A launch then
    /// handed off at once, its session never ended while any environment was up (ps lists the whole
    /// Mac), and Stop ended Wine's services.
    static func carriesName(_ text: some StringProtocol, _ name: String) -> Bool {
        guard !name.isEmpty else { return false }
        var from = text.startIndex
        while from < text.endIndex, let r = text.range(of: name, range: from..<text.endIndex) {
            if r.lowerBound == text.startIndex
                || (nameStarts.contains(text[text.index(before: r.lowerBound)]) && !isInWindowsFolder(text, before: r.lowerBound)) {
                return true
            }
            from = text.index(after: r.lowerBound)
        }
        return false
    }

    /// Whether the path written before `start`, back to a space, a quote or the line's start, is
    /// Windows' own folder or one in it, in either spelling (`c:\windows\system32\`,
    /// `/.../drive_c/windows/system32/`).
    private static func isInWindowsFolder<S: StringProtocol>(_ text: S, before start: S.Index) -> Bool {
        var from = start
        while from > text.startIndex, !" \t\n\"".contains(text[text.index(before: from)]) { from = text.index(before: from) }
        return pathForm(text[from..<start]).range(of: "^[a-z]:/windows(/|$)|/drive_c/windows(/|$)", options: .regularExpression) != nil
    }

    /// True when any process listing line carries one of the markers (`carries`). `ps` is the text
    /// of `ps axww`, a parameter so the rule is testable without processes.
    public static func isAlive(markers: [String], ps: String) -> Bool {
        let wanted = normalized(markers)
        guard !wanted.isEmpty else { return false }
        let text = normalized(ps)
        return wanted.contains { carries(text, $0) }
    }

    /// The same, line by line, leaving out lines that carry one of `excluding`. With nothing to
    /// leave out it is `isAlive(markers:ps:)`.
    public static func isAlive(markers: [String], excluding: [String], ps: String) -> Bool {
        guard !excluding.isEmpty else { return isAlive(markers: markers, ps: ps) }
        let wanted = normalized(markers), unwanted = normalized(excluding)
        return normalized(ps).split(whereSeparator: \.isNewline).contains { line in
            wanted.contains { carries(line, $0) } && !unwanted.contains { line.contains($0) }
        }
    }

    public static func isAlive(_ session: GameSession, ps: String) -> Bool {
        isAlive(session.rule, names: [], ps: ps)
    }

    /// The same, also counting a line that runs one of `names` (from `programNames`), as a whole
    /// name on the line (`carriesName`): the program, or a path on the line.
    public static func isAlive(_ session: GameSession, names: Set<String>, ps: String) -> Bool {
        isAlive(session.rule, names: names, ps: ps)
    }

    public static func isAlive(_ rule: GameProcessRule, names: Set<String>, ps: String) -> Bool {
        if isAlive(markers: rule.markers, excluding: rule.excluding, ps: ps) { return true }
        let wanted = Set(normalized(Array(names)))
        guard !wanted.isEmpty else { return false }
        let unwanted = normalized(rule.excluding)
        return normalized(ps).split(whereSeparator: \.isNewline).contains { line in
            !unwanted.contains(where: { line.contains($0) }) && wanted.contains { carriesName(line, $0) }
        }
    }

    /// The game's program names, from the listing lines that carry its markers: the file name of
    /// the first `.exe` after the marker, lowercased. Wine shows a process's Windows command line
    /// in `ps`, and a game that starts itself again with only its file name on that line shows no
    /// folder ("relaunch.exe child", measured 2026-11-12), so its session ended within ten seconds
    /// while it ran on (Civilization IV's tutorial, highball-db#1168). Names seen while the markers
    /// matched keep the session alive. Only a folder marker teaches (`isFolderMarker`): a marker
    /// that is a program's file name or path counts as that program already, and an `.exe` after it
    /// is an argument's.
    public static func programNames(_ session: GameSession, ps: String) -> Set<String> {
        programNames(session.rule, ps: ps)
    }

    public static func programNames(_ rule: GameProcessRule, ps: String) -> Set<String> {
        var names: Set<String> = []
        let wanted = normalized(rule.markers).filter { isFolderMarker($0) }, unwanted = normalized(rule.excluding)
        guard !wanted.isEmpty else { return [] }
        for line in normalized(ps).split(whereSeparator: \.isNewline) where !unwanted.contains(where: { line.contains($0) }) {
            for marker in wanted {
                guard let at = line.range(of: marker),
                      let exe = line[at.upperBound...].range(of: ".exe") else { continue }
                let path = line[at.lowerBound..<exe.upperBound]
                let name = path.split(whereSeparator: { $0 == "\\" || $0 == "/" }).last.map { $0.lowercased() } ?? ""
                if !name.isEmpty { names.insert(name) }
            }
        }
        return names
    }

    // MARK: Process facts (ProcessTable.facts): a process's command line and working directory

    /// The program a process runs, in `pathForm`: its first word, or, for a Windows path whose
    /// spaces split it into words (an unquoted `C:\Program Files\...`), the words up to the one
    /// ending in `.exe`.
    static func program(of process: ProcessFacts) -> String {
        guard let first = process.arguments.first else { return "" }
        var words = first
        if !first.lowercased().hasSuffix(".exe"), first.range(of: #"^[A-Za-z]:[\\/]"#, options: .regularExpression) != nil {
            var taken = [first]
            for word in process.arguments.dropFirst().prefix(8) {
                taken.append(word)
                if word.lowercased().hasSuffix(".exe") { words = taken.joined(separator: " "); break }
            }
        }
        return pathForm(words)
    }

    /// A program's file name, with `.exe` when it was started without one.
    static func exeName(of program: String) -> String {
        let name = program.split(separator: "/").last.map(String.init) ?? program
        return name.hasSuffix(".exe") ? name : name + ".exe"
    }

    /// Programs under Steam's own folder, outside steamapps: the client, its helpers
    /// (x86launcher, the web helper, the overlay) and whatever Steam adds there later. The client's
    /// processes and `steamHelpers` count by their file name too, wherever Steam lies.
    static func isSteamProgram(_ program: String) -> Bool {
        if SteamRestart.isClientProcess(argv0: program) || steamHelpers.contains(exeName(of: program)) { return true }
        let underSteam = ["c:/program files (x86)/steam/", "c:/program files/steam/"].contains { program.hasPrefix($0) }
        return underSteam && !program.contains("/steamapps/")
    }

    /// Steam's helpers beside the client's own processes (SteamRestart.isClientProcess), which
    /// stopping the client leaves alone: the launchers it starts games through and the 64-bit overlay.
    static let steamHelpers: Set<String> = ["x86launcher.exe", "x64launcher.exe", "gameoverlayui64.exe"]

    /// Windows' and Wine's own programs, which a game starts by their bare name with its folder as
    /// their working directory: a console, cmd for a batch file, Explorer for a folder. Rule 4 of
    /// `isGameProcess` already wants the program's file in the folder, which these are not. The list
    /// stays for a game that ships a file of the same name.
    static let windowsPrograms: Set<String> = ["winedbg.exe", "conhost.exe", "cmd.exe", "start.exe", "explorer.exe",
                                                "msiexec.exe", "rundll32.exe", "regsvr32.exe"]

    static func isWindowsProgram(_ program: String) -> Bool {
        !program.contains("/") && windowsPrograms.contains(exeName(of: program))
    }

    /// Where a program named by a relative path lies, for a process working `below` the install
    /// folder (the parts of its working directory under it): its parts in the folder. Nil for a
    /// program named by a full path (a drive letter, a leading separator) or by one that leaves
    /// the folder. `program` is in `pathForm`.
    static func partsInFolder(of program: String, below: [Substring]) -> [Substring]? {
        guard !program.hasPrefix("/"), program.range(of: "^[a-z]:", options: .regularExpression) == nil else { return nil }
        var parts = below
        for part in program.split(separator: "/") where part != "." {
            if part == ".." {
                guard !parts.isEmpty else { return nil }
                parts.removeLast()
            } else {
                parts.append(part)
            }
        }
        return parts
    }

    /// Whether one process of the game's environment is the game. In order:
    /// 1. A process whose command line could not be read, or one of Steam's own programs
    ///    (`isSteamProgram`), never is.
    /// 2. A process carrying one of `excluding` is not.
    /// 3. A process whose command line carries a marker is (`carries`: repeated separators as one,
    ///    a file name as a whole name).
    /// 4. A Wine process working in the install folder is when its program is an `.exe` named by
    ///    a relative path that stays in the folder and leads to a file there (`Synergia.exe`,
    ///    `lib\windows-i686\Synergia.exe`, `liesInFolder`): a game a launcher started that way and
    ///    left, or one started again by its bare file name. A command line carries a bare or
    ///    relative name only when its starter wrote one: CreateProcess given such a line, cmd
    ///    running the program itself, a game relaunching itself, a launcher started by its bare
    ///    name. start.exe turns a bare name into a quoted full path, which counts by a marker. A
    ///    program named by a full path counts by a marker only, which a full path into the folder
    ///    carries. Wine starts a program in its parent's current directory unless told otherwise,
    ///    and its working directory stays there for as long as it runs, so a store client or a tool
    ///    the game started (Ubisoft Connect, the EA app, a mod manager) works in the game's folder,
    ///    and a program listing the folder works there for a moment (NtQueryDirectoryFile's
    ///    fchdir). Neither is the game, nor is a shell in Terminal working there (no Wine process),
    ///    a program whose file is not in the folder (notepad.exe, reg.exe, Steam's overlay started
    ///    by its bare name), or a _CommonRedist installer.
    /// 5. A process running one of `names` (learned by `programNames`) is, unless it works in
    ///    another game's steamapps/common folder.
    /// The caller passes only the environment's processes (ProcessTable.facts), which keeps two
    /// environments apart.
    public static func isGameProcess(_ process: ProcessFacts, rule: GameProcessRule, names: Set<String> = []) -> Bool {
        let program = program(of: process)
        guard !program.isEmpty, !isSteamProgram(program) else { return false }
        let line = normalized(process.arguments.joined(separator: " "))
        if normalized(rule.excluding).contains(where: { line.contains($0) }) { return false }
        if normalized(rule.markers).contains(where: { carries(line, $0) }) { return true }
        let cwd = process.workingDirectory.map { pathForm($0) }
        // The install folder the process works in, as the rule writes it, and the parts of the
        // working directory under it. Nil outside every folder.
        let inFolder: (folder: String, below: [Substring])? = cwd.flatMap { cwd in
            rule.folders.lazy.compactMap { written -> (folder: String, below: [Substring])? in
                let folder = pathForm(written)
                guard folder.count > 1 else { return nil }
                if cwd == folder { return (written, []) }
                return cwd.hasPrefix(folder + "/") ? (written, cwd.dropFirst(folder.count + 1).split(separator: "/")) : nil
            }.first
        }
        if process.isWine, let inFolder, inFolder.below.first != "_commonredist", program.hasSuffix(".exe"),
           !isWindowsProgram(program), liesInFolder(program, folder: inFolder.folder, below: inFolder.below) {
            return true
        }
        let wanted = Set(names.map { $0.lowercased() })
        guard !wanted.isEmpty, wanted.contains(exeName(of: program)) else { return false }
        return inFolder != nil || !(cwd?.contains("/steamapps/common/") ?? false)
    }

    /// Whether a program named by a relative path (in `pathForm`) is a file of the install folder,
    /// for a process working `below` it: relative to where the process works, or to a folder above
    /// that up to the install folder, for a launcher that started it from there with the program's
    /// own folder as its working directory. Each candidate in the folder and outside _CommonRedist
    /// costs one stat, which finds the file whatever the case of its name on the Mac's usual
    /// case-insensitive volumes. On a case-sensitive one a name written in another case than on
    /// disk takes a walk down its folders (`findsIgnoringCase`). Only a process that passed every
    /// other check of rule 4 gets here.
    static func liesInFolder(_ program: String, folder: String, below: [Substring]) -> Bool {
        var caseSensitive: Bool?
        for depth in stride(from: below.count, through: 0, by: -1) {
            guard let parts = partsInFolder(of: program, below: Array(below.prefix(depth))), !parts.isEmpty,
                  parts.first != "_commonredist" else { continue }
            var st = stat()
            if stat(([folder] + parts.map(String.init)).joined(separator: "/"), &st) == 0 {
                if st.st_mode & S_IFMT == S_IFREG { return true }
                continue
            }
            if caseSensitive == nil { caseSensitive = pathconf(folder, _PC_CASE_SENSITIVE) != 0 }
            if caseSensitive == true, findsIgnoringCase(parts[...], in: folder) { return true }
        }
        return false
    }

    /// Whether `parts` (normalized, so lowercased) lead from `folder` to a file, each name compared
    /// without case: one directory listing a level.
    static func findsIgnoringCase(_ parts: ArraySlice<Substring>, in folder: String) -> Bool {
        guard let part = parts.first else {
            var st = stat()
            return stat(folder, &st) == 0 && st.st_mode & S_IFMT == S_IFREG
        }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder) else { return false }
        return names.contains { normalized($0) == part && findsIgnoringCase(parts.dropFirst(), in: folder + "/" + $0) }
    }

    /// The game's processes among the environment's.
    public static func gamePIDs(_ rule: GameProcessRule, names: Set<String> = [], among processes: [ProcessFacts]) -> [pid_t] {
        processes.filter { isGameProcess($0, rule: rule, names: names) }.map(\.pid)
    }

    /// The game's program names from the environment's processes, as `programNames(_:ps:)` learns
    /// them: a process whose program lies under a folder marker (Synergia Demo's Synergia.exe,
    /// started with doubled backslashes), never one matched by its folder alone, which could be any
    /// helper the game started.
    public static func programNames(_ rule: GameProcessRule, among processes: [ProcessFacts]) -> Set<String> {
        let wanted = normalized(rule.markers).filter { isFolderMarker($0) }, unwanted = normalized(rule.excluding)
        guard !wanted.isEmpty else { return [] }
        var names: Set<String> = []
        for process in processes {
            let program = program(of: process)
            guard program.hasSuffix(".exe"), !isSteamProgram(program) else { continue }
            let line = normalized(process.arguments.joined(separator: " "))
            guard !unwanted.contains(where: { line.contains($0) }) else { continue }
            // A folder marker keeps its closing separator, so Portal's never matches Portal 2's.
            let marks = wanted.map { pathForm($0) + "/" }
            if marks.contains(where: { program.contains($0) }) { names.insert(exeName(of: program)) }
        }
        return names
    }

    /// Whether the game runs: by the `ps` text as before, or by the environment's processes.
    public static func isRunning(_ rule: GameProcessRule, names: Set<String>, ps: String, processes: [ProcessFacts]) -> Bool {
        isAlive(rule, names: names, ps: ps) || processes.contains { isGameProcess($0, rule: rule, names: names) }
    }

    public static func isRunning(_ session: GameSession, names: Set<String>, ps: String, processes: [ProcessFacts]) -> Bool {
        isRunning(session.rule, names: names, ps: ps, processes: processes)
    }

    /// Whether a process of an environment is a Steam game, any of them, for never restarting
    /// or quitting Steam under one (WineRunner.steamGameIsRunning): it works in a
    /// steamapps/common folder and is not one of Steam's own programs, which Wine moves into a
    /// folder they list. An installer of the game counts, as before.
    public static func isSteamGameProcess(_ process: ProcessFacts) -> Bool {
        guard let cwd = process.workingDirectory, pathForm(cwd).contains("/steamapps/common/") else { return false }
        return !isSteamProgram(program(of: process))
    }

    /// One look at the Mac's processes for a game: the `ps` text and, when its rule names a
    /// folder, its environment's processes (ProcessTable.facts).
    public struct Sighting: Sendable, Equatable {
        public var ps: String
        public var processes: [ProcessFacts]
        public init(ps: String, processes: [ProcessFacts] = []) { self.ps = ps; self.processes = processes }
    }

    /// What `ps` needs to print a command line as it is. Highball started from Finder has no
    /// LANG, and ps then writes every byte outside ASCII as an escape ("M-d"), so a game folder
    /// with Chinese letters or an accent never matched its own process line (Sense's demo,
    /// highball#879, measured 2026-12-08), nor did anything under a home folder named with one.
    public static let psEnvironment = ["LC_ALL": "en_US.UTF-8"]

    public static func currentProcessList() -> String {
        (try? Shell.capture("/bin/ps", ["axww"], env: psEnvironment)) ?? ""
    }

    /// Process ids of the game's own processes inside a prefix. Used by Stop, by bringing a game
    /// forward and by moving it to a display; Steam and the wineserver are left alone so a second
    /// game can follow without a cold start.
    public static func pids(ofPrefix prefix: URL, markers: [String], excluding: [String] = []) -> [pid_t] {
        gamePIDs(GameProcessRule(markers: markers, excluding: excluding), among: ProcessTable.facts(ofPrefix: prefix))
    }

    public static func pids(ofPrefix prefix: URL, session: GameSession) -> [pid_t] {
        gamePIDs(session.rule, among: ProcessTable.facts(ofPrefix: prefix))
    }

    public static func append(_ record: SessionRecord, to logs: URL) {
        let file = logs.appending(path: "sessions.jsonl")
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        guard var data = try? enc.encode(record) else { return }
        data.append(0x0A)
        if let h = try? FileHandle(forWritingTo: file) { try? h.seekToEnd(); try? h.write(contentsOf: data); try? h.close() }
        else { try? data.write(to: file) }
    }
}

/// The games the app sees running, by library id, kept in a small file in the home for the command
/// line: `highball play --wait` returns once its game has quit, so a frontend that starts games
/// (ES-DE, highball#432) gets control back then, and Highball and Steam stay as they are. The app
/// rewrites the file at every change; its process id and executable make a file left behind by an
/// app that is gone read as nothing known, never as a game still running.
public struct RunningGames: Codable, Sendable, Equatable {
    public var pid: Int32
    public var executable: String
    public var games: [String]

    public init(pid: Int32, executable: String, games: [String]) {
        self.pid = pid; self.executable = executable; self.games = games
    }

    public static func file(in paths: HighballPaths) -> URL { paths.home.appending(path: "running.json") }

    /// What the running app writes: its own process and the library ids of its sessions.
    public static func write(_ games: [String], paths: HighballPaths) {
        let me = RunningGames(pid: getpid(), executable: Bundle.main.executableURL?.resolvingSymlinksInPath().path ?? "", games: games)
        try? paths.ensure()
        if let data = try? JSONEncoder().encode(me) { try? data.write(to: file(in: paths), options: .atomic) }
    }

    public static func read(paths: HighballPaths) -> RunningGames? {
        guard let data = try? Data(contentsOf: file(in: paths)) else { return nil }
        return try? JSONDecoder().decode(RunningGames.self, from: data)
    }

    /// The library ids running now, or nil when no app that wrote the file is running.
    public static func current(paths: HighballPaths, isLive: (RunningGames) -> Bool = RunningGames.isLive) -> Set<String>? {
        guard let state = read(paths: paths), isLive(state) else { return nil }
        return Set(state.games)
    }

    /// The writer still runs: its process exists and is the same program, so a process id reused
    /// after a crash does not count.
    public static func isLive(_ state: RunningGames) -> Bool {
        guard state.pid > 0, kill(state.pid, 0) == 0 else { return false }
        var buffer = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(state.pid, &buffer, UInt32(buffer.count)) > 0 else { return false }
        let path = URL(fileURLWithPath: String(cString: buffer)).resolvingSymlinksInPath().path
        return state.executable.isEmpty || path == state.executable
    }
}

/// How `highball play --wait` follows its game, one look at a time: first until the app lists the
/// game as running, then until it no longer does or the app has quit. A game that never starts (a
/// question in the app left unanswered, a launch that failed) stops the wait after `startTimeout`.
public enum PlayWait {
    public enum Phase: Equatable, Sendable { case starting, running }
    public enum Step: Equatable, Sendable {
        case keepWaiting(Phase)
        case ended
        case neverStarted
    }

    /// `running` is what RunningGames.current read: nil when no Highball app runs.
    public static func step(_ phase: Phase, id: String, running: Set<String>?, waited: TimeInterval,
                            startTimeout: TimeInterval) -> Step {
        let listed = running?.contains(id) == true
        switch phase {
        case .starting:
            if listed { return .keepWaiting(.running) }
            return waited >= startTimeout ? .neverStarted : .keepWaiting(.starting)
        case .running:
            return listed ? .keepWaiting(.running) : .ended
        }
    }
}
