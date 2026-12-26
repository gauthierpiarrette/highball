import Foundation

/// Steam can stop a launch dead and wait for an answer the player never sees.
///
/// A publisher licence agreement is the common one: Steam draws an "EULA … Accept / Cancel"
/// dialog inside its own window, and until it is answered the game process starts and then
/// sits at a few megabytes forever. From outside, that is indistinguishable from a hang — the
/// run log is clean, the process exists, and if the Steam window is behind something else the
/// dialog is never seen at all (issue #74). Seen with two different publishers on first launch
/// after install.
///
/// Steam says so plainly in `logs/console_log.txt`:
///
///     GameAction [AppID 1174180, ActionID 1] : LaunchApp changed task to ShowEula with ""
///     GameAction [AppID 1174180, ActionID 1] : LaunchApp waiting for user response to ShowEula ""
///
/// and, once answered, either continues the same action:
///
///     GameAction [AppID 3240220, ActionID 2] : LaunchApp continues with user response "ShowInterstitials"
///
/// or starts a new one. So the newest GameAction line tells the whole story.
///
/// The catch is that Steam passes through several "waiting for user response" states it answers
/// itself within the same second (ShowInterstitials, CreatingProcess). Only a wait that *stands*
/// is a wait on a person, which is what `patience` is for.
public enum SteamGameAction {
    /// How long a wait must stand before it counts as waiting on a person rather than on Steam.
    public static let patience: TimeInterval = 10

    public struct Pending: Equatable, Sendable {
        /// The Steam app being launched.
        public var appID: Int
        /// Steam's own name for what it is waiting on, e.g. `ShowEula`.
        public var task: String
        /// When the wait started.
        public var since: Date
        /// Identifies one launch attempt, so a caller can act once per attempt.
        public var actionID: Int

        public init(appID: Int, task: String, since: Date, actionID: Int) {
            self.appID = appID; self.task = task; self.since = since; self.actionID = actionID
        }
    }

    /// Pure decision over `console_log.txt` lines in file order. Returns the wait only if the
    /// newest GameAction line is a wait that has stood for `patience`.
    public static func pending(lines: [String], now: Date) -> Pending? {
        guard let last = lines.reversed().lazy.compactMap(parse).first else { return nil }
        guard case .waiting(let task) = last.step else { return nil }
        guard now.timeIntervalSince(last.at) >= patience else { return nil }
        return Pending(appID: last.appID, task: task, since: last.at, actionID: last.actionID)
    }

    /// Reads the bottle's Steam console log and decides. No log means nothing to judge.
    public static func pending(steamRoot: URL, now: Date = Date()) -> Pending? {
        let log = steamRoot.appending(path: "logs/console_log.txt")
        guard let text = try? String(contentsOf: log, encoding: .utf8) else { return nil }
        // Split on isNewline, never on the character "\n": Steam's logs are CRLF and Swift treats
        // CRLF as one Character, so splitting on "\n" hands back the whole file as one line.
        return pending(lines: text.split(whereSeparator: \.isNewline).map(String.init), now: now)
    }

    /// A sentence for the player. `name` is the game's title when we know it.
    public static func message(for pending: Pending, name: String?) -> String {
        let game = name ?? "this game"
        switch pending.task {
        case "ShowEula":
            return "Steam is waiting for you to accept the licence agreement for \(game). It is in the Steam window."
        default:
            return "Steam is waiting for an answer before it starts \(game). It is in the Steam window."
        }
    }

    // MARK: - Launches, for a problem report

    /// One launch attempt as Steam's log tells it: the times of its first and last lines as Steam
    /// wrote them, the app and Steam's number for the attempt, and its steps in file order. A
    /// launch that ends on a wait nobody answered has the wait as its last line, so the last time
    /// is when Steam reached the wait and says nothing of how long it stood. The gap from it to the
    /// report's own time, which the section's title gives, is the most the wait can have stood,
    /// since Steam may have been quit or restarted in between and the section does not show that
    /// (highball#998).
    struct Launch: Equatable {
        var stamp: String
        var lastStamp: String
        var appID: Int
        var actionID: Int
        var steps: [Step]

        /// When the launch last wrote a line, for a report: nil when that was its first line's
        /// time, the time of day when it was the same day, and the whole stamp when the day changed.
        var lastSeen: String? {
            guard lastStamp != stamp else { return nil }
            let first = stamp.split(separator: " "), last = lastStamp.split(separator: " ")
            guard first.count == 2, last.count == 2, first[0] == last[0] else { return lastStamp }
            return String(last[1])
        }
    }

    /// Steam numbers its actions from 1 again each time the client starts, so one AppID and
    /// ActionID pair names launches days apart in the same log (14 pairs for 171 launches in a
    /// console_log.txt here, 2026-12-26). The line Steam opens every client start with ends all the
    /// actions before it.
    static let clientStartMarker = "] Client version: "

    /// The launches in `lines`, ordered by the line each wrote last, so a launch that was still
    /// waiting when a newer one completed comes after it. A game launched through a client that is
    /// already running is a new action of that client, so the launch that started the client and
    /// the one that failed later are told apart here, which the Wine log cannot do, since it is the
    /// client's (highball#749, highball#998).
    static func launches(lines: [String]) -> [Launch] {
        var launches: [Launch] = []
        var lastLine: [Int] = []
        var open: [String: Int] = [:]
        for (i, raw) in lines.enumerated() {
            if raw.contains(clientStartMarker) { open = [:]; continue }
            // The stamp stays text. No date is needed here, and a DateFormatter for each of the
            // 551 GameAction lines in a 256 KB tail took 112 ms of a report (measured 2026-12-26).
            guard let line = fields(raw) else { continue }
            let key = "\(line.appID)/\(line.actionID)"
            if let n = open[key] {
                launches[n].steps.append(line.step)
                launches[n].lastStamp = line.stamp
                lastLine[n] = i
            } else {
                open[key] = launches.count
                launches.append(Launch(stamp: line.stamp, lastStamp: line.stamp, appID: line.appID,
                                       actionID: line.actionID, steps: [line.step]))
                lastLine.append(i)
            }
        }
        return launches.indices.sorted { lastLine[$0] < lastLine[$1] }.map { launches[$0] }
    }

    /// The steps as a report prints them. A step repeated at once is printed once (Steam wrote
    /// DownloadingDepots twice in one second here), and a task change followed by a wait on that
    /// same task is printed as the wait alone, since Steam writes both for every wait. A wait
    /// answered at once with its own name is one step, `ShowInterstitials (waited)`: Steam waits
    /// on and answers ShowInterstitials and CreatingProcess itself in every launch, and printed as
    /// two steps each they filled a third of a launch's line and read as if a person had answered.
    /// An answer of another name is kept, since it says which way the launch went
    /// (`SynchronizingCloud answered IgnorePendingCloudSessions`), and a wait with no answer stays
    /// `waits on ShowLaunchOption`, the step where a launch stood.
    static func shownSteps(_ steps: [Step]) -> [String] {
        var shown: [String] = []
        var last: Step?
        for step in steps where step != last {
            switch (last, step) {
            case (.changedTask(let changed)?, .waiting(let task)) where changed == task:
                shown[shown.count - 1] = step.text
            case (.waiting(let task)?, .answered(let answer)):
                shown[shown.count - 1] = answer == task ? "\(task) (waited)" : "\(task) answered \(answer)"
            default:
                shown.append(step.text)
            }
            last = step
        }
        return shown
    }

    /// One line for a report: when the launch started, its AppID and ActionID, its last `maxSteps`
    /// steps in order, and when it last wrote a line if that was later. The earliest steps go
    /// first while `fits` refuses the line, since where a launch stopped is in its last ones, and
    /// a `…` says steps were left out. Nil when not even the last step fits.
    static func summary(_ launch: Launch, maxSteps: Int, fits: (String) -> Bool) -> String? {
        let head = "\(launch.stamp) AppID \(launch.appID), ActionID \(launch.actionID): "
        let end = launch.lastSeen.map { " (last \($0))" } ?? ""
        let all = shownSteps(launch.steps)
        var steps = Array(all.suffix(maxSteps))
        func line() -> String { head + ((steps.count < all.count ? ["…"] : []) + steps).joined(separator: ", ") + end }
        while !fits(line()), steps.count > 1 { steps.removeFirst() }
        return fits(line()) ? line() : nil
    }

    // MARK: - Parsing

    enum Step: Equatable {
        /// `changed task to <task> with "…"`
        case changedTask(String)
        /// `waiting for user response to <task> "…"`
        case waiting(String)
        /// `continues with user response "<answer>"`
        case answered(String)
        /// Anything else Steam says of an action, such as `failed with AppError_5`.
        case other(String)

        /// Longest text of an `other` step a report keeps. Steam's are short, and a report has
        /// little room.
        static let maxOtherCharacters = 48

        var text: String {
            switch self {
            case .changedTask(let task): return task
            case .waiting(let task): return "waits on \(task)"
            case .answered(let answer): return "answered \(answer)"
            case .other(let text):
                return text.count > Self.maxOtherCharacters ? text.prefix(Self.maxOtherCharacters) + "…" : text
            }
        }
    }

    struct Line: Equatable {
        var at: Date
        var appID: Int
        var actionID: Int
        var step: Step
    }

    /// `[2026-09-10 02:42:04] GameAction [AppID 1174180, ActionID 1] : LaunchApp waiting for user response to ShowEula ""`
    static func parse(_ line: String) -> Line? {
        guard let fields = fields(line), let at = timestamp(line) else { return nil }
        return Line(at: at, appID: fields.appID, actionID: fields.actionID, step: fields.step)
    }

    /// A GameAction line's parts, its stamp as Steam wrote it.
    static func fields(_ line: String) -> (stamp: String, appID: Int, actionID: Int, step: Step)? {
        guard let ids = line.range(of: "GameAction [AppID "), let stamp = stamp(line) else { return nil }
        let rest = line[ids.upperBound...]
        guard let close = rest.firstIndex(of: "]") else { return nil }
        let inside = rest[rest.startIndex..<close]                   // "1174180, ActionID 1"
        let parts = inside.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let appID = Int(parts.first ?? "") else { return nil }
        let actionID = Int(parts.count > 1 ? parts[1].replacingOccurrences(of: "ActionID ", with: "") : "") ?? 0
        return (stamp, appID, actionID, step(String(rest[rest.index(after: close)...])))
    }

    /// What one GameAction line says, from the text after its `]`:
    /// ` : LaunchApp changed task to ShowEula with ""`.
    static func step(_ tail: String) -> Step {
        var text = Substring(tail.trimmingCharacters(in: .whitespacesAndNewlines))
        if text.hasPrefix(":") { text = text.dropFirst().drop(while: \.isWhitespace) }
        if text.hasPrefix("LaunchApp ") { text = text.dropFirst("LaunchApp ".count) }
        if let task = word(after: "waiting for user response to ", in: text) { return .waiting(task) }
        if let task = word(after: "changed task to ", in: text) { return .changedTask(task) }
        if let answer = word(after: "continues with user response ", in: text) { return .answered(answer) }
        // Steam ends most of its lines with an empty argument, which says nothing.
        if text.hasSuffix(#" with """#) { text = text.dropLast(#" with """#.count) }
        return .other(String(text))
    }

    /// The word after `marker` in `text`, or the whole of a quoted value there, its quotes
    /// dropped. Nil when there is none.
    static func word(after marker: String, in text: Substring) -> String? {
        guard let m = text.range(of: marker) else { return nil }
        let rest = text[m.upperBound...]
        let found = rest.first == "\""
            ? rest.dropFirst().prefix { $0 != "\"" }
            : rest.prefix { !$0.isWhitespace }
        let value = found.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        return value.isEmpty ? nil : value
    }

    /// The `yyyy-MM-dd HH:MM:SS` a line opens with, as Steam wrote it.
    static func stamp(_ line: String) -> String? {
        guard line.first == "[", let close = line.firstIndex(of: "]") else { return nil }
        return String(line[line.index(after: line.startIndex)..<close])
    }

    /// Steam writes `[yyyy-MM-dd HH:MM:SS]` in local time, with no zone.
    static func timestamp(_ line: String) -> Date? {
        guard let stamp = stamp(line) else { return nil }
        return stampFormatter(.current).date(from: stamp)
    }

    /// `date` as Steam stamps its lines. Under Wine, Steam writes the Mac's local time, so a time
    /// given this way can be set against its stamps (the console log's newest line and the file's
    /// modification time agreed to the second here, 2026-12-26).
    static func stamp(at date: Date, in zone: TimeZone = .current) -> String {
        stampFormatter(zone).string(from: date)
    }

    /// The POSIX locale keeps the digits and the Gregorian calendar whatever the Mac's own settings.
    private static func stampFormatter(_ zone: TimeZone) -> DateFormatter {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"; f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = zone
        return f
    }
}
