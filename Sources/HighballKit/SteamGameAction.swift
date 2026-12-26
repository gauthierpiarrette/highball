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
/// or starts a new one.
///
/// So each launch tells its own story in its own lines, and the newest GameAction line of the log
/// does not tell it: a line of another game's launch, written while a dialog stood, would hide the
/// dialog. A wait ends when its launch writes again, when the client starts again (Steam numbers
/// its actions from 1 again then, and a client that was quit answers nothing), when the same game
/// is launched again, and after `maxAge`. Of the 15 waits that got no answer line in this Mac's
/// two console logs (2026-09-19 to 2026-12-25), 14 ended at a client start. The 15th, a licence
/// agreement Steam's window shows accepted 5 s in, ended at a relaunch of its game, which went
/// through without it (2026-09-19). Measured 2026-12-26.
///
/// The catch is that Steam passes through two "waiting for user response" states it answers
/// itself in every launch (ShowInterstitials, CreatingProcess), within the same second as a rule,
/// but for up to 58 s while its window is still loading after a client start. Only a wait that
/// *stands* is a wait on a person, which is what `patience(for:)` is for.
public enum SteamGameAction {
    /// How long a wait must stand before it counts as waiting on a person rather than on Steam:
    /// a licence agreement (highball#74), the launch option chooser, another session's game, the
    /// cloud's pending sessions, and any task not seen yet. The quickest a person answered one of
    /// these in the console logs here took 24 s (SynchronizingCloud, twice), so 10 s loses none
    /// (measured 2026-12-26).
    public static let patience: TimeInterval = 10

    /// The waits Steam answers itself, with the wait's own name, from the code of its window. In
    /// this Mac's two console logs all 307 ShowInterstitials waits and all 297 CreatingProcess
    /// waits went on under their own name, within the second as a rule, and none is known to have
    /// needed a person. Nothing logs who answered, so that is inferred from their timing: a person
    /// clicking through an interstitial would write the same line. Just after a client start,
    /// while Steam's window was still loading, they stood up to 58 s (ShowInterstitials,
    /// 2026-12-25, Steam's interface log holding only the window's request for it, 23 s in), 25 s
    /// and 22 s (CreatingProcess). With the 10 s of `patience` the player was told three times
    /// that Steam waited for an answer when, by all signs, nobody had to give one (measured
    /// 2026-12-26).
    static let answeredBySteam: Set<String> = ["ShowInterstitials", "CreatingProcess"]

    /// About twice the longest of those 58 s, so a slow start sets off nothing, and an interstitial
    /// that really waits on a person is still reported. Replayed over both logs every 8 s, 30 s
    /// gave one notice nobody needed and 59 s or more gave none (2026-12-26).
    static let patienceForSteamsOwnWaits: TimeInterval = 120

    /// How long a wait on `task` must stand before it counts as a wait on a person.
    static func patience(for task: String) -> TimeInterval {
        answeredBySteam.contains(task) ? patienceForSteamsOwnWaits : patience
    }

    /// A wait older than this is over, though no line says so. The longest a dialog stood in the
    /// console logs here before it was answered was 306 s (a game playing in another session,
    /// 2026-09-30), and the ones nobody answered stood 137 to 207 s until Steam restarted. A
    /// licence agreement accepted 5 s in, by Steam's interface log, got no console line at all and
    /// stayed its launch's last word for 706 s, until the game was launched again (2026-09-19).
    /// 600 s is about twice 306 s (measured 2026-12-26).
    ///
    /// The cost: a dialog that has already stood 600 s when the app first looks (the app opened
    /// late, or the Mac woke from sleep) is never reported, where the newest line of the log used
    /// to be reported at once. And the age is Steam's stamp read against the Mac's clock and zone,
    /// which agreed to the second here (see `stamp(at:in:)`). Were they more than 600 s apart, as
    /// a wrong zone in Wine would make them, every wait would look too old or still to come and go
    /// unreported. Highball sets no zone of its own for Wine (checked 2026-12-26).
    static let maxAge: TimeInterval = 600

    public struct Pending: Equatable, Sendable {
        /// The Steam app being launched.
        public var appID: Int
        /// Steam's own name for what it is waiting on, e.g. `ShowEula`.
        public var task: String
        /// When the wait started, the time of its line.
        public var since: Date
        /// Steam's number for the launch attempt. It starts from 1 again at each client start.
        public var actionID: Int

        public init(appID: Int, task: String, since: Date, actionID: Int) {
            self.appID = appID; self.task = task; self.since = since; self.actionID = actionID
        }

        /// Names this one wait, so a caller can act once per wait. Steam numbers its actions from
        /// 1 again at each client start, so the same game, action and task can come back after a
        /// restart in the same run of the app. Keyed on those alone, a replay of this Mac's console
        /// logs kept 4 later waits quiet with one run of the app per sitting (measured 2026-12-26).
        /// The wait's own time tells them apart, and it is the same at every poll of one wait.
        public var key: String {
            "\(appID)#\(actionID)#\(task)#\(Int(since.timeIntervalSince1970))"
        }
    }

    /// Pure decision over `console_log.txt` lines in file order: the waits that stand, newest
    /// first. Each launch since the newest client start is judged on its own: one whose last step
    /// is a wait that has stood for its task's `patience(for:)`, and for no longer than `maxAge`,
    /// is pending unless a newer launch of the same game began after the wait. Every one comes
    /// back, not only the newest, so a caller that has told the player of the newest can still
    /// tell of an older one. Returning the newest alone, a dialog that stood behind a newer one
    /// was seen only by a poll that came before the newer one had stood its patience (a made-up
    /// pair of waits 2 s apart, 2026-12-26). In this Mac's logs no two waits stood past their
    /// patience at once (20 did, one at a time, checked 2026-12-26).
    public static func pending(lines: [String], now: Date) -> [Pending] {
        // The actions before the newest client start are over, since the client that asked is gone.
        let start = lines.lastIndex { $0.contains(clientStartMarker) }.map { $0 + 1 } ?? 0
        let all = launches(lines: Array(lines[start...]))
        return all.reversed().compactMap { launch in
            guard case .waiting(let task)? = launch.steps.last, let since = date(launch.lastStamp) else { return nil }
            let stood = now.timeIntervalSince(since)
            guard stood >= patience(for: task), stood <= maxAge else { return nil }
            guard !all.contains(where: { $0.appID == launch.appID && $0.firstLine > launch.lastLine }) else { return nil }
            return Pending(appID: launch.appID, task: task, since: since, actionID: launch.actionID)
        }
    }

    /// Reads the newest part of the bottle's Steam console log and decides. No log means nothing
    /// to judge. The app asks every 8 s while the client runs, and the log grows for as long as the
    /// client keeps it (774 KB here). Read whole, it was read again at every poll, and one byte
    /// that is not UTF-8 anywhere in it made the read fail, so no wait was seen again until Steam
    /// moved the file aside (a probe, 2026-12-26). The tail is decoded with each bad byte replaced.
    /// Over a copy of that 774 KB log a poll now takes 20 ms, where the whole read took 58 ms
    /// (debug build on the M1 Pro, 2026-12-26). console_log.previous.txt is read as well, in front,
    /// only when console_log.txt was read whole and `goesOnFromPrevious` says a wait in the
    /// previous file could still count.
    public static func pending(steamRoot: URL, now: Date = Date()) -> [Pending] {
        let logs = steamRoot.appending(path: "logs")
        guard let current = tail(of: logs.appending(path: "console_log.txt")) else { return [] }
        var read = lines(current.text)
        if current.isWhole, goesOnFromPrevious(read, now: now),
           let previous = tail(of: logs.appending(path: "console_log.previous.txt")) {
            read = lines(previous.text) + read
        }
        return pending(lines: read, now: now)
    }

    /// Whether the lines of a console_log.txt read whole may go on from a wait that is still in
    /// console_log.previous.txt. Steam moves the file aside while the client runs, in the middle
    /// of a launch: the previous file here is 524284 bytes and ends at 2026-09-29 19:29:43 with a
    /// launch's DelayLaunch, the new one opens with two empty lines and that launch's
    /// CreatingProcess in the same second, and its first client start came at 19:59:25. A wait
    /// standing when that happens is in the previous file alone. It can count only while the new
    /// file holds no client start, which ends every action before it, and while the new file's
    /// first line is no older than `maxAge`, since the wait is older still (checked 2026-12-26).
    static func goesOnFromPrevious(_ lines: [String], now: Date) -> Bool {
        guard !lines.contains(where: { $0.contains(clientStartMarker) }) else { return false }
        guard let first = lines.lazy.compactMap(timestamp).first else { return true }
        return now.timeIntervalSince(first) <= maxAge
    }

    /// A sentence for the player. `name` is the game's title when we know it.
    public static func message(for pending: Pending, name: String?) -> String {
        let game = name ?? "this game"
        switch pending.task {
        case "ShowEula":
            return "Steam is waiting for you to accept the licence agreement for \(game). It is in the Steam window."
        // The launch option chooser (highball#998). Steam's interface log names it, with
        // "OnGameActionUserRequest: 730 LaunchApp ShowLaunchOption" and "showing launch options 730
        // Counter-Strike 2", five times from 2026-08-30 to 2026-09-15 (webhelper_js.previous.txt
        // here). The console line, "waiting for user response to ShowLaunchOption", is inferred, not
        // seen: no console log here holds a chooser, and every other task that interface log shows
        // Steam asking for has its console line in that form (checked 2026-12-26).
        case "ShowLaunchOption":
            return "Steam is waiting for you to choose how to start \(game). It is in the Steam window."
        default:
            return "Steam is waiting for an answer before it starts \(game). It is in the Steam window."
        }
    }

    // MARK: - Reading the console log

    /// How much of the console log's end the 8 s poll reads. The last 256 KB of a console_log.txt
    /// of 774 KB here went back to 2026-10-18 and held 551 GameAction lines and 59 client starts,
    /// and the watch needs only the launches since the newest client start and their waits of the
    /// last `maxAge` (measured 2026-12-26).
    static let maxConsoleTailBytes = 256 << 10

    /// The last `maxBytes` of a file at most, the line cut at the start left out, and whether the
    /// file was read whole. Steam's console log grows for as long as the client keeps it, to many
    /// MB, and only its newest launches matter, to the wait watch and to a report.
    static func tail(of url: URL, maxBytes: Int = maxConsoleTailBytes) -> (text: String, isWhole: Bool)? {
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

    /// Split on isNewline, never on the character "\n": Steam's logs are CRLF and Swift treats
    /// CRLF as one Character, so splitting on "\n" hands back the whole file as one line.
    static func lines(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline).map(String.init)
    }

    // MARK: - Launches, for the wait watch and a problem report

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
        /// Where the launch's first and last lines are in the lines it was read from.
        var firstLine = 0
        var lastLine = 0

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
                launches[n].lastLine = i
            } else {
                open[key] = launches.count
                launches.append(Launch(stamp: line.stamp, lastStamp: line.stamp, appID: line.appID,
                                       actionID: line.actionID, steps: [line.step], firstLine: i, lastLine: i))
            }
        }
        // Each line belongs to one launch, so no two launches end on the same line.
        return launches.sorted { $0.lastLine < $1.lastLine }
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
        stamp(line).flatMap(date)
    }

    /// A stamp as Steam wrote it, read in local time.
    static func date(_ stamp: String) -> Date? {
        stampFormatter(.current).date(from: stamp)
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
