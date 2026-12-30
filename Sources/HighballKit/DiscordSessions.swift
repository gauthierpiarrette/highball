import Foundation

/// Presence follows the sessions Highball already tracks. It never enumerates processes.
public enum DiscordSessions {
    public static func games(_ sessions: [GameSession]) -> [DiscordRunningGame] {
        sessions.map { session in
            DiscordRunningGame(identity: session.id.uuidString, title: session.title, steamID: session.appid,
                               executable: session.markers.first { $0.lowercased().hasSuffix(".exe") },
                               started: session.started)
        }
    }

    /// Reuse a session watcher's existing look, then read only the game's PIDs: the `ps` lines that
    /// run the game as the session watch reads them (SessionWatch.isAlive: repeated separators as
    /// one, a file name as a whole name, the learned `names`), then, for a game whose command line
    /// names no folder, the environment's processes that work in its folder (SessionWatch.gamePIDs).
    /// The prefix check keeps similarly named games in different environments apart.
    public static func environment(for session: GameSession, prefix: URL, seen: SessionWatch.Sighting,
                                   names: Set<String> = []) -> [String: String]? {
        let root = prefix.resolvingSymlinksInPath().path
        func inherited(_ pid: pid_t) -> [String: String]? {
            guard let command = ProcessTable.commandLineAndEnvironment(of: pid),
                  let winePrefix = command.environment["WINEPREFIX"],
                  URL(fileURLWithPath: winePrefix).resolvingSymlinksInPath().path == root else { return nil }
            return command.environment
        }
        let rule = session.rule
        for line in seen.ps.split(whereSeparator: \.isNewline) where SessionWatch.isAlive(rule, names: names, ps: String(line)) {
            guard let first = line.split(whereSeparator: \.isWhitespace).first, let pid = Int32(first),
                  let environment = inherited(pid) else { continue }
            return environment
        }
        for pid in SessionWatch.gamePIDs(rule, names: names, among: seen.processes) {
            if let environment = inherited(pid) { return environment }
        }
        return nil
    }

    /// The same from a `ps` snapshot alone.
    public static func environment(for session: GameSession, prefix: URL, processList: String) -> [String: String]? {
        environment(for: session, prefix: prefix, seen: SessionWatch.Sighting(ps: processList))
    }
}
