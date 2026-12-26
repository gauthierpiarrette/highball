import Foundation
import Darwin

/// One process as seen from outside: its command line as the kernel holds it (for a Wine process,
/// the Windows command line split into words, Wine's build_argv), its working directory, and
/// whether it is a Wine process. Wine sets a program's Unix working directory once, when it
/// creates the process: the Windows current directory it is given, its parent's when none is
/// (ntdll's get_unix_curdir and spawn_process). A later change of the Windows current directory
/// leaves it where it was (cmd after `cd /d` kept its first one, measured), and it moves only for
/// a moment, to list a folder. So a game started by its bare file name from its own folder works
/// in that folder.
public struct ProcessFacts: Sendable, Equatable {
    public let pid: pid_t
    public let arguments: [String]
    /// As the kernel reports it, every link resolved (`/private/var`, not `/var`). Nil when it
    /// could not be read.
    public let workingDirectory: String?
    /// Whether its environment names a Wine prefix. Every Wine process of an environment Highball
    /// started does, since Wine hands its Unix environment on to every program it starts, games
    /// started by Steam included. False for a process whose environment the kernel hides (Apple's
    /// own programs, a shell in Terminal) or that has no WINEPREFIX: it belongs to the environment
    /// only by working in it (ProcessTable.belongs), and is never a game by its folder.
    public let isWine: Bool

    public init(pid: pid_t, arguments: [String], workingDirectory: String?, isWine: Bool) {
        self.pid = pid; self.arguments = arguments; self.workingDirectory = workingDirectory; self.isWine = isWine
    }
}

/// The processes of a Wine prefix, seen from outside, and how to end them.
///
/// `wineserver -k` asks the server to kill its clients, and the server does so by signalling
/// each client thread. A client parked in the Mac driver's Cocoa run loop does not always act
/// on that before the server is gone, and once the server is gone nobody kills it: on this
/// machine a bottle's `services.exe`, `svchost.exe`, `plugplay.exe`, `explorer.exe` and
/// `rpcss.exe` outlived a day of stops, still holding the prefix's server directory (issue #48).
/// A server that died abnormally leaves the same debris, and `wineserver -w` only waits for
/// the server.
///
/// Every Wine process of a prefix runs with its working directory inside the prefix (Highball
/// launches into `drive_c`, Wine's own system processes sit in `drive_c/windows`), and the
/// server's working directory is the prefix's server directory, named from the prefix path's
/// device and inode. Both come from `proc_pidinfo`, no `lsof` or `ps` parsing. The one gap is
/// a program started with a working directory outside the prefix (a Z: drive launch), which
/// the server itself still kills on a normal stop.
public enum ProcessTable {
    /// Wine's server directory for a prefix: `/tmp/.wine-<uid>/server-<dev>-<inode>`.
    public static func serverDirectory(forPrefix prefix: URL) -> URL? {
        var st = stat()
        guard stat(prefix.path, &st) == 0 else { return nil }
        return URL(fileURLWithPath: "/tmp/.wine-\(getuid())/server-\(String(UInt64(st.st_dev), radix: 16))-\(String(st.st_ino, radix: 16))")
    }

    /// All process ids visible to this user.
    static func allPIDs() -> [pid_t] {
        let bytes = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard bytes > 0 else { return [] }
        var buf = [pid_t](repeating: 0, count: Int(bytes) / MemoryLayout<pid_t>.size + 64)
        let got = proc_listpids(UInt32(PROC_ALL_PIDS), 0, &buf, Int32(buf.count * MemoryLayout<pid_t>.size))
        guard got > 0 else { return [] }
        return buf[0..<Int(got) / MemoryLayout<pid_t>.size].filter { $0 > 0 }
    }

    /// Working directory of a process, or nil when it cannot be read (not ours, gone).
    public static func workingDirectory(of pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        return withUnsafePointer(to: &info.pvi_cdir.vip_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
    }

    /// A process's memory in bytes, or nil when it cannot be read (not ours, gone). The footprint
    /// (`ri_phys_footprint`) is Activity Monitor's Memory column: the memory the process has
    /// written, its compressed and swapped pages included. The resident size (`ri_resident_size`)
    /// counts only the pages in memory now, and under memory pressure a process that touches
    /// nothing has its pages compressed first (`BugReport.gameProcesses(among:)`).
    static func memory(of pid: pid_t) -> (footprint: UInt64, resident: UInt64)? {
        var info = rusage_info_v2()
        // proc_pid_rusage takes the struct's address as its rusage_info_t pointer.
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) }
        }
        guard status == 0 else { return nil }
        return (info.ri_phys_footprint, info.ri_resident_size)
    }

    /// Resolves symlinks and private/tmp aliases the way the kernel reports them.
    static func canonical(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    /// Whether a working directory belongs to the prefix: inside it, or its server directory.
    /// Pure, so it is tested without processes.
    public static func belongs(workingDirectory cwd: String, toPrefix prefix: String, serverDirectory: String?) -> Bool {
        let root = prefix.hasSuffix("/") ? prefix : prefix + "/"
        if cwd == prefix || cwd.hasPrefix(root) { return true }
        if let server = serverDirectory, cwd == server || cwd.hasPrefix(server + "/") { return true }
        return false
    }

    /// Whether a process belongs to the prefix. A Wine process carries WINEPREFIX in its
    /// environment (Wine hands the whole Unix environment on to every process it starts, games
    /// started by Steam included), and that decides. The working directory is the fallback, for
    /// processes whose environment cannot be read (Apple platform binaries such as /bin/sh) or
    /// that have no WINEPREFIX. A working directory alone misattributes a game whose folder is a
    /// link into another environment, since the kernel reports the resolved path: stopping that
    /// other environment ended the game, and stopping its own missed it (2026-10-06, Forza
    /// Horizon 6 running in FH6Rec, its folder linked into M4W10). Pure, so it is tested
    /// without processes.
    public static func belongs(environmentPrefix: String?, workingDirectory cwd: String?, toPrefix prefix: String,
                               serverDirectory: String?) -> Bool {
        if let environmentPrefix, !environmentPrefix.isEmpty { return environmentPrefix == prefix }
        guard let cwd else { return false }
        return belongs(workingDirectory: cwd, toPrefix: prefix, serverDirectory: serverDirectory)
    }

    /// Process ids that belong to the prefix, never our own.
    public static func processes(ofPrefix prefix: URL) -> [pid_t] {
        matchingProcesses(in: [prefix]) { _ in true }[prefix]?.map(\.pid) ?? []
    }

    /// The prefix's processes with their command line and working directory, from the one
    /// enumeration `processes(ofPrefix:)` makes, for telling a game's processes apart
    /// (SessionWatch.isGameProcess). Nothing more is read per process than before.
    public static func facts(ofPrefix prefix: URL) -> [ProcessFacts] {
        (matchingProcesses(in: [prefix]) { _ in true }[prefix] ?? []).map { match in
            ProcessFacts(pid: match.pid, arguments: match.arguments, workingDirectory: match.workingDirectory,
                         isWine: !(match.environment["WINEPREFIX"] ?? "").isEmpty)
        }
    }

    /// A process `matchingProcesses` matched to a prefix, with what it read of it on the way.
    struct Match {
        let pid: pid_t
        let environment: [String: String]
        let arguments: [String]
        let workingDirectory: String
    }

    /// Match selected processes to all prefixes from one system enumeration. Read each command
    /// line once and resolve its working directory only when it has no explicit WINEPREFIX.
    static func matchingProcesses(in prefixes: [URL], including: (String?) -> Bool) -> [URL: [Match]] {
        guard !prefixes.isEmpty else { return [:] }
        let roots = Set(prefixes).map { (url: $0, path: canonical($0.path),
                                    server: serverDirectory(forPrefix: $0).map { canonical($0.path) }) }
        let me = getpid()
        var resolved: [String: String] = [:]
        var matches: [URL: [Match]] = [:]
        for pid in allPIDs() where pid != me {
            guard let cwd = workingDirectory(of: pid) else { continue }
            let info = commandLineAndEnvironment(of: pid)
            guard including(info?.arguments.first) else { continue }
            let environment = info?.environment ?? [:]
            let declared = environment["WINEPREFIX"].flatMap { path -> String? in
                guard !path.isEmpty else { return nil }
                if let hit = resolved[path] { return hit }
                let pathOnDisk = canonical(path)
                resolved[path] = pathOnDisk
                return pathOnDisk
            }
            let fallback = declared == nil ? canonical(cwd) : nil
            for root in roots where belongs(environmentPrefix: declared, workingDirectory: fallback,
                                            toPrefix: root.path, serverDirectory: root.server) {
                matches[root.url, default: []].append(Match(pid: pid, environment: environment, arguments: info?.arguments ?? [],
                                                            workingDirectory: cwd))
            }
        }
        return matches
    }

    /// Command line, environment and executable path of a process we own, from `KERN_PROCARGS2`.
    /// Nil when the kernel refuses (not ours, restricted) or the process is gone. The environment
    /// comes back empty for Apple platform binaries (`/bin/sleep`, `/bin/sh`). Wine's binaries are
    /// not platform binaries, so theirs is readable.
    public static func commandLineAndEnvironment(of pid: pid_t) -> (arguments: [String], environment: [String: String], executablePath: String)? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0 else { return nil }
        return commandLineAndEnvironment(procargs: size < buf.count ? Array(buf.prefix(size)) : buf)
    }

    /// The `KERN_PROCARGS2` bytes read in order: argc as an Int32, the executable path and the NULs
    /// that pad it, argc strings, then the environment. The executable path is the one the process
    /// was started by, as it was given and not resolved: Wine 11's server read
    /// `.../engine/lib/wine/../../bin/wineserver` there, `.../engine/bin/wineserver` from
    /// proc_pidpath (measured 2026-12-26). For a Wine process it is the loader's path, whatever
    /// command line Wine put in place of the loader's own (`isWineLoader`). An empty argument is
    /// kept where it stands. Wine leaves a hole there: its loader moves the program's command line
    /// left over its own path and zero fills the rest (ntdll's rebuild_argv), so the kernel's argc
    /// counts one string more than the program has, and some 125 NULs sit before the environment.
    /// Split at every NUL, the first environment entry came back as the last argument and was
    /// missing from the environment (`["ProbeGame.exe", "COMMAND_MODE=unix2003"]` on Wine 10 r30
    /// and Wine 11 r35), and a WINEPREFIX that came first made a Wine process look like none
    /// (`ping -n 150 127.0.0.1` read as five arguments, the fifth `WINEPREFIX=...`, Wine 10 r30,
    /// 2026-12-26). Empty arguments at the end are dropped, entries without `=` left out of the
    /// environment. Nil for a buffer that ends before its arguments do. Pure, so it is tested on
    /// bytes.
    static func commandLineAndEnvironment(procargs bytes: [UInt8]) -> (arguments: [String], environment: [String: String], executablePath: String)? {
        let start = MemoryLayout<Int32>.size
        guard bytes.count > start else { return nil }
        let argc = Int(bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        guard argc >= 0 else { return nil }
        var at = start
        // The string at `at`, up to its NUL or the end of the buffer, and `at` past it.
        func string() -> String? {
            guard at < bytes.count else { return nil }
            let end = bytes[at...].firstIndex(of: 0) ?? bytes.count
            defer { at = end + 1 }
            return String(decoding: bytes[at..<end], as: UTF8.self)
        }
        func skipNULs() { while at < bytes.count, bytes[at] == 0 { at += 1 } }
        guard let executablePath = string() else { return nil }
        skipNULs()
        var arguments: [String] = []
        for _ in 0..<argc {
            guard let argument = string() else { return nil }
            arguments.append(argument)
        }
        while arguments.last?.isEmpty == true { arguments.removeLast() }
        var environment: [String: String] = [:]
        while true {
            skipNULs()
            guard let entry = string() else { break }
            guard let eq = entry.firstIndex(of: "=") else { continue }
            environment[String(entry[..<eq])] = String(entry[entry.index(after: eq)...])
        }
        return (arguments, environment, executablePath)
    }

    /// The file names a Wine loader runs under: `wine`, and on Wines before 9 `wine64` and the
    /// preloaders that take their place (ntdll's preloader_exec).
    static let wineLoaderNames: Set<String> = ["wine", "wine64", "wine-preloader", "wine64-preloader"]

    /// Whether an executable path (`commandLineAndEnvironment`) is a Wine loader, so the process
    /// runs a Windows program and its command line is the one Wine built for it. Wine starts every
    /// Windows process through its loader, by `<folder of ntdll.so>/wine` where an engine has one
    /// there and by the engine's `bin/wine` where it has not (ntdll's init_paths), and the kernel
    /// keeps the path as it was given. Measured 2026-12-26 on the Wine 11 engine r35: the first
    /// process, which Highball starts by `engine/bin/wine`, and the cmd.exe, ping and services.exe
    /// it led to all read `.../engines/x64-crossover26.3-r35/engine/lib/wine/x86_64-unix/wine`
    /// from KERN_PROCARGS2 and proc_pidpath alike. Wine 10.0 has no loader beside ntdll.so and
    /// builds the path from its library folder, `.../engine/lib/wine/../../bin/wine` (its source,
    /// not measured here). An arm64 engine's `lib/wine/aarch64-unix/wine` is a link to the `wine`
    /// in Highball's signed WineLoader.app (WineLoaderHelper). When WINEDLLPATH is set, a
    /// CrossOver-based engine's ntdll starts a Windows program by a link to its loader instead,
    /// named after the program, in a `winetemp-...` folder of the user's temporary folder
    /// (preloader_exec in the Wine 11 r35 ntdll.so, read from its code), so a path in such a folder
    /// is a loader too. The server is no loader, and neither is the x87 sidecar Wine starts a
    /// 32-bit program through, which leaves the program to a child it starts by the loader. Pure.
    static func isWineLoader(executablePath path: String) -> Bool {
        let file = path as NSString
        return wineLoaderNames.contains(file.lastPathComponent)
            || (file.deletingLastPathComponent as NSString).lastPathComponent.hasPrefix("winetemp-")
    }

    /// The wineserver currently serving a prefix, if one runs: the process holding the write lock
    /// on `lock` in the prefix's server directory, which is how Wine's own `wineserver -k` finds
    /// it (kill_lock_owner in server/request.c). The working directory alone does not tell.
    /// `wineserver -k` and `wineserver -w` move into the server directory too, the second for as
    /// long as it waits, and the kernel lists a newer process first, so a waiting helper came
    /// back as the server and `liveServerSync` and `liveServerEnvironment` read the helper's
    /// environment (highball#862, measured with the r35 engine's wineserver). Asking the lock is
    /// one open and one fcntl, cheaper than the process scan it replaces whenever a server runs.
    /// When nobody holds the lock (no server, or one that has not taken it yet) the working
    /// directory decides as before, with the helpers left out.
    public static func liveServer(forPrefix prefix: URL) -> pid_t? {
        guard let server = serverDirectory(forPrefix: prefix).map({ canonical($0.path) }) else { return nil }
        return liveServer(inServerDirectory: server)
    }

    /// `liveServer(forPrefix:)` for a server directory in canonical form, as `liveServer(forPrefix:)`
    /// passes it, so a test can give it a directory of its own.
    static func liveServer(inServerDirectory server: String) -> pid_t? {
        if let owner = serverLockOwner(inServerDirectory: server) { return owner }
        let me = getpid()
        return allPIDs().first { pid in
            guard pid != me, let cwd = workingDirectory(of: pid), canonical(cwd) == server else { return false }
            return !isServerHelper(arguments: commandLineAndEnvironment(of: pid)?.arguments ?? [])
        }
    }

    /// The process holding the server's lock, nil when nobody holds it or there is no lock file.
    /// The server locks the file's first byte for writing and keeps it until it exits, so a
    /// query for a write lock there names it, the request Wine's `wineserver -k` makes. The
    /// query takes no lock, and a file opened read only is enough for it on macOS, where a
    /// read-only and a write-only descriptor named a child holding the lock alike (measured
    /// 2026-12-26). Highball holds no lock on the file, so closing it releases nothing.
    static func serverLockOwner(inServerDirectory server: String) -> pid_t? {
        let fd = open(server + "/lock", O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var query = flock()
        query.l_type = Int16(F_WRLCK)
        query.l_whence = Int16(SEEK_SET)
        query.l_start = 0
        query.l_len = 1
        guard fcntl(fd, F_GETLK, &query) != -1, query.l_type == Int16(F_WRLCK), query.l_pid > 0 else { return nil }
        return query.l_pid
    }

    /// Whether a process in a server directory is a `wineserver` asked to stop the server or wait
    /// for it, rather than the server. Wine reads `-k` with a signal joined on (`-k9`), `--kill`
    /// with one after `=`, a long switch cut short while it stays unambiguous (`--ki`), and short
    /// switches run together (`-fk`), where the optional argument of `-d`, `-k` or `-p` takes the
    /// rest of the word (parse_options in server/main.c), so each counts here. Pure.
    static func isServerHelper(arguments: [String]) -> Bool {
        arguments.dropFirst().contains { argument in
            if argument.hasPrefix("--") {
                let name = argument.dropFirst(2).prefix(while: { $0 != "=" })
                return !name.isEmpty && ("kill".hasPrefix(name) || "wait".hasPrefix(name))
            }
            guard argument.hasPrefix("-") else { return false }
            for letter in argument.dropFirst() {
                if letter == "k" || letter == "w" { return true }
                if letter == "d" || letter == "p" { return false }
            }
            return false
        }
    }

    /// The sync mode a running wineserver was started with, read from its environment. Wine
    /// fixes the mode when the server starts, and a client started with a different one dies at
    /// `msync_init` ("Failed to open msync shared memory file", issue #32). Nil when no server
    /// runs or its environment cannot be read.
    public static func liveServerSync(forPrefix prefix: URL) -> SyncMode? {
        guard let pid = liveServer(forPrefix: prefix),
              let env = commandLineAndEnvironment(of: pid)?.environment,
              // The kernel hides the environment of Apple platform binaries; Wine's server is not
              // one, and Highball always sets both variables, so their absence means "unknown",
              // never "off".
              env["WINEMSYNC"] != nil || env["WINEESYNC"] != nil else { return nil }
        return SyncMode(environment: env)
    }

    /// The environment a running wineserver was started with, nil when none runs. Wine's
    /// `services.exe` and every Windows service it starts inherit exactly this environment,
    /// however the service was later asked for, because the prefix boots them once from the
    /// first process that started the server.
    public static func liveServerEnvironment(forPrefix prefix: URL) -> [String: String]? {
        guard let pid = liveServer(forPrefix: prefix) else { return nil }
        return commandLineAndEnvironment(of: pid)?.environment
    }

    /// Whether nothing but Wine's own plumbing and Windows services runs in the prefix, so the
    /// server can be restarted without ending anything a person started.
    ///
    /// The tell is the working directory: `services.exe`, `winedevice.exe`, `plugplay.exe`,
    /// `rpcss.exe`, `svchost.exe` and `explorer.exe` work in `drive_c/windows`, and services.exe
    /// starts every Windows service there too (Rockstar's, EA's, anti-cheat services; measured
    /// 2026-09-18). Programs Highball or a launcher started work in their own folder. Pure, so
    /// it is tested without processes.
    public static func isIdle(workingDirectories: [String], prefix: String, serverDirectory: String?) -> Bool {
        let root = prefix.hasSuffix("/") ? prefix : prefix + "/"
        let windows = root + "drive_c/windows"
        return workingDirectories.allSatisfy { cwd in
            if let server = serverDirectory, cwd == server || cwd.hasPrefix(server + "/") { return true }
            return cwd == windows || cwd.hasPrefix(windows + "/")
        }
    }

    /// Whether a prefix process is Wine's own plumbing (or the server) rather than a program:
    /// plumbing works in `drive_c/windows`, the server in its `/tmp` server directory. The
    /// rule `bottle ps` prints and the environment invariant asserts against. Pure.
    public static func isPlumbing(executable exe: String, workingDirectory cwd: String, prefix: String) -> Bool {
        let root = prefix.hasSuffix("/") ? prefix : prefix + "/"
        let windows = root + "drive_c/windows"
        if cwd == windows || cwd.hasPrefix(windows + "/") { return true }
        let name = exe.replacingOccurrences(of: "\\", with: "/").split(separator: "/").last.map(String.init) ?? exe
        return name == "wineserver" || name.hasSuffix("/wineserver")
    }

    /// `isPlumbing` for a running process, by its working directory and, for the server, its
    /// command line. False when the process is already gone.
    public static func isPlumbing(_ pid: pid_t, prefix: URL) -> Bool {
        guard let cwd = workingDirectory(of: pid) else { return false }
        let exe = commandLineAndEnvironment(of: pid)?.arguments.first ?? ""
        return isPlumbing(executable: exe, workingDirectory: canonical(cwd), prefix: canonical(prefix.path))
    }

    public static func isIdle(prefix: URL) -> Bool {
        let root = canonical(prefix.path)
        let server = serverDirectory(forPrefix: prefix).map { canonical($0.path) }
        let cwds = processes(ofPrefix: prefix).compactMap { workingDirectory(of: $0) }.map(canonical)
        return isIdle(workingDirectories: cwds, prefix: root, serverDirectory: server)
    }

    /// Ends the given processes: SIGTERM, a grace period, then SIGKILL for whatever is left.
    /// Returns the ids that had to be killed the hard way.
    @discardableResult
    public static func terminate(_ pids: [pid_t], grace: TimeInterval = 2) -> [pid_t] {
        guard !pids.isEmpty else { return [] }
        for pid in pids { kill(pid, SIGTERM) }
        let deadline = Date().addingTimeInterval(grace)
        var alive = pids
        while !alive.isEmpty && Date() < deadline {
            usleep(100_000)
            alive = alive.filter { kill($0, 0) == 0 }
        }
        for pid in alive { kill(pid, SIGKILL) }
        return alive
    }
}
