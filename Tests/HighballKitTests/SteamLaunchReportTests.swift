import XCTest
@testable import HighballKit

/// highball#749 and highball#998: a game launched through a Steam client that is already running
/// writes into the log of the launch that started the client, so the report's log named another
/// game. The report now adds Steam's own record of its newest launches. The lines here are made up
/// in the shape of a bottle's logs/console_log.txt (2026-12-26). ShowLaunchOption is the name
/// Steam's interface log gave its launch option chooser here. No console log on this Mac holds one.
final class SteamLaunchReportTests: XCTestCase {
    /// The report's time as the section's title gives it, fixed so the tests are pure.
    private let reportedAt = "2026-12-20 22:10:03"

    private func action(_ app: Int, _ id: Int, _ stamp: String, _ says: [String]) -> [String] {
        says.map { "[\(stamp)] GameAction [AppID \(app), ActionID \(id)] : LaunchApp \($0)" }
    }

    private let throughToTheGame = [
        #"changed task to CheckShaderDepotManifest with """#,
        #"changed task to RunningInstallScript with """#,
        #"changed task to SynchronizingStats with """#,
        #"changed task to ShowInterstitials with """#,
        #"waiting for user response to ShowInterstitials """#,
        #"continues with user response "ShowInterstitials""#,
        #"changed task to SiteLicenseSeatCheckout with """#,
        #"changed task to DelayLaunch with """#,
        #"changed task to CreatingProcess with """#,
        #"waiting for user response to CreatingProcess """#,
        #"continues with user response "CreatingProcess""#,
        #"changed task to WaitingGameWindow with """#,
        #"changed task to Completed with """#,
    ]
    private let throughToTheGameShown = "CheckShaderDepotManifest, RunningInstallScript, SynchronizingStats, "
        + "ShowInterstitials (waited), SiteLicenseSeatCheckout, DelayLaunch, CreatingProcess (waited), "
        + "WaitingGameWindow, Completed"

    /// A client started for Fallout New Vegas, and Halo MCC launched through it an hour later,
    /// stopped at the launch option chooser.
    private var clientThenAnotherGame: [String] {
        ["[2026-12-20 20:01:02] Client version: 1766000000",
         "[2026-12-20 20:01:09] Console Log Start",
         #"[2026-12-20 20:01:31] ExecCommandLine: ""C:\Program Files (x86)\Steam\steam.exe" -silent -applaunch 22380""#]
        + action(22380, 1, "2026-12-20 20:01:31", throughToTheGame)
        + [#"[2026-12-20 20:01:40] Game process added : AppID 22380 ""C:\Program Files (x86)\Steam\steamapps\common\Fallout New Vegas\FalloutNV.exe"", ProcID 412, IP 0.0.0.0:0"#,
           #"[2026-12-20 20:40:12] Game process removed: AppID 22380 ""C:\Program Files (x86)\Steam\steamapps\common\Fallout New Vegas\FalloutNV.exe"", ProcID 412"#,
           #"[2026-12-20 21:02:55] ExecCommandLine: ""C:\Program Files (x86)\Steam\steam.exe" -silent -applaunch 976730""#]
        + action(976730, 2, "2026-12-20 21:02:55", Array(throughToTheGame.prefix(6)))
        + action(976730, 2, "2026-12-20 21:02:56", [#"changed task to ShowLaunchOption with """#,
                                                     #"waiting for user response to ShowLaunchOption """#])
    }

    func testALaterLaunchThroughTheRunningClientIsNamedWithItsWait() throws {
        let section = try XCTUnwrap(BugReport.steamLaunchSection(consoleLog: clientThenAnotherGame.joined(separator: "\n"), reportedAt: reportedAt))
        let lines = section.components(separatedBy: "\n")
        XCTAssertEqual(lines.count, 3, section)
        XCTAssertEqual(lines[1], "2026-12-20 20:01:31 AppID 22380, ActionID 1: " + throughToTheGameShown)
        XCTAssertEqual(lines[2], "2026-12-20 21:02:55 AppID 976730, ActionID 2: CheckShaderDepotManifest, RunningInstallScript, "
                       + "SynchronizingStats, ShowInterstitials (waited), waits on ShowLaunchOption (last 21:02:56)",
                       "the launch that failed comes last, with where Steam stopped it and when it last wrote")
    }

    /// The wait's own time reads the same whether the report came a second or an hour after it,
    /// so the title gives the report's time to set against it (highball#998).
    func testTheTitleGivesTheReportTimeToSetAgainstAFinalWait() throws {
        let console = clientThenAnotherGame.joined(separator: "\r\n")
        let soon = try XCTUnwrap(BugReport.steamLaunchSection(consoleLog: console, reportedAt: "2026-12-20 21:02:58"))
        let late = try XCTUnwrap(BugReport.steamLaunchSection(consoleLog: console, reportedAt: "2026-12-20 22:10:03"))
        XCTAssertEqual(soon.components(separatedBy: "\n").first,
                       "Steam's newest launches (Steam/logs/console_log.txt), report at 2026-12-20 21:02:58:")
        XCTAssertEqual(late.components(separatedBy: "\n").first,
                       "Steam's newest launches (Steam/logs/console_log.txt), report at 2026-12-20 22:10:03:")
        XCTAssertEqual(soon.components(separatedBy: "\n").dropFirst(), late.components(separatedBy: "\n").dropFirst(),
                       "the launches alone cannot tell the two reports apart")
        XCTAssertTrue(late.hasSuffix("waits on ShowLaunchOption (last 21:02:56)"), late)
    }

    /// The report's time is written as Steam stamps its lines and in the same clock, so it reads
    /// back as Steam's stamps do.
    func testTheReportTimeIsInSteamsFormat() {
        let at = Date(timeIntervalSince1970: 1_797_804_603)   // 2026-12-20 22:10:03 UTC
        XCTAssertEqual(SteamGameAction.stamp(at: at, in: TimeZone(identifier: "UTC")!), "2026-12-20 22:10:03")
        XCTAssertEqual(SteamGameAction.stamp(at: at, in: TimeZone(identifier: "Asia/Tokyo")!), "2026-12-21 07:10:03")
        XCTAssertEqual(SteamGameAction.timestamp("[\(SteamGameAction.stamp(at: at))] Client version: 1766000000"), at)
    }

    func testCRLFReadsAsLF() throws {
        let lf = try XCTUnwrap(BugReport.steamLaunchSection(consoleLog: clientThenAnotherGame.joined(separator: "\n"), reportedAt: reportedAt))
        let crlf = try XCTUnwrap(BugReport.steamLaunchSection(consoleLog: clientThenAnotherGame.joined(separator: "\r\n") + "\r\n", reportedAt: reportedAt))
        XCTAssertEqual(crlf, lf)
        XCTAssertFalse(crlf.contains("\r"))
    }

    func testAHeaderThatIsNotASteamLaunchGivesNoSection() {
        let drive = "/Users/name/Library/Application Support/Highball/bottles/Gaming/drive_c"
        for header in ["# wine \(drive)/Program Files (x86)/Halo/mcclauncher.exe -steam",
                       "# wine \(drive)/Program Files (x86)/Steam/steamapps/common/Game/steam.exe",
                       "# wine \(drive)/Program Files (x86)/Steam/bin/cef/steamwebhelper.exe",
                       "# wine wineboot -u",
                       #"# wine C:\Program Files (x86)\Steam\steam.exe -silent"#] {
            XCTAssertNil(BugReport.steamFolder(launchedBy: "# gin e bottle=Gaming renderer=dxvk\n\(header)\n# exit=0"), header)
        }
        XCTAssertNil(BugReport.steamFolder(launchedBy: "info:  Game: FalloutNV.exe\n"), "no header at all")
        XCTAssertNil(BugReport.steamLaunchSection(forLog: "# wine \(drive)/Games/Halo/MCC.exe\n", reportedAt: reportedAt))
    }

    func testASteamOnAnExternalVolumeWithSpacesIsFound() throws {
        let steam = "/Volumes/Game Disk/Highball Home/bottles/My Games/drive_c/Program Files (x86)/STEAM"
        XCTAssertEqual(BugReport.steamFolder(launchedBy: "# gin e bottle=My Games\n# wine \(steam)/Steam.EXE -silent -applaunch 22380 -windowed\n")?.path,
                       steam)
        XCTAssertEqual(BugReport.steamFolder(launchedBy: "# wine \(steam)/steam.exe\n")?.path, steam, "with no arguments")

        // The same shape on disk, read through the header.
        let root = FileManager.default.temporaryDirectory.appending(path: "hb steam \(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "Game Disk/Highball Home/bottles/My Games/drive_c/Program Files (x86)/Steam")
        try FileManager.default.createDirectory(at: folder.appending(path: "logs"), withIntermediateDirectories: true)
        try clientThenAnotherGame.joined(separator: "\r\n")
            .write(to: folder.appending(path: "logs/console_log.txt"), atomically: true, encoding: .utf8)
        let log = "# gin e bottle=My Games renderer=dxvk\n# wine \(folder.path)/steam.exe -silent -applaunch 22380\n"
        let section = try XCTUnwrap(BugReport.steamLaunchSection(forLog: log, reportedAt: reportedAt))
        XCTAssertTrue(section.hasSuffix("waits on ShowLaunchOption (last 21:02:56)"), section)
        XCTAssertTrue(section.hasPrefix("Steam's newest launches (Steam/logs/console_log.txt), report at 2026-12-20 22:10:03:\n"),
                      "two launches send the report to console_log.previous.txt, and there is none here")

        // No console log, or one without a launch, gives no section.
        try "[2026-12-20 20:01:02] Client version: 1766000000\r\n[2026-12-20 20:01:09] Console Log Start\r\n"
            .write(to: folder.appending(path: "logs/console_log.txt"), atomically: true, encoding: .utf8)
        XCTAssertNil(BugReport.steamLaunchSection(forLog: log, reportedAt: reportedAt))
        try FileManager.default.removeItem(at: folder.appending(path: "logs/console_log.txt"))
        XCTAssertNil(BugReport.steamLaunchSection(forLog: log, reportedAt: reportedAt))
    }

    /// Steam numbers actions from 1 again at each client start, so one AppID and ActionID can be
    /// two launches days apart.
    func testAClientStartEndsTheActionsBeforeIt() {
        let lines = ["[2026-12-11 15:50:00] Client version: 1766000000"]
            + action(319510, 1, "2026-12-11 15:57:10", throughToTheGame)
            + ["[2026-12-25 06:10:00] Client version: 1766000000"]
            + action(319510, 1, "2026-12-25 06:15:44", Array(throughToTheGame.prefix(5)))
        let launches = SteamGameAction.launches(lines: lines)
        XCTAssertEqual(launches.map(\.stamp), ["2026-12-11 15:57:10", "2026-12-25 06:15:44"])
        XCTAssertEqual(launches.last?.steps.last, .waiting("ShowInterstitials"))
    }

    /// highball#998: Steam waits on and answers ShowInterstitials and CreatingProcess itself in
    /// every launch, and printed as a wait and an answer each they filled a third of a line and cut
    /// the third launch of a real log to almost nothing.
    func testAWaitSteamAnswersAtOnceIsOneStep() {
        func shown(_ says: [String]) -> [String] {
            SteamGameAction.shownSteps(says.map { SteamGameAction.step(" : LaunchApp \($0)") })
        }
        XCTAssertEqual(shown(Array(throughToTheGame[3...5])), ["ShowInterstitials (waited)"])
        XCTAssertEqual(shown([#"waiting for user response to CreatingProcess """#, #"continues with user response "CreatingProcess""#]),
                       ["CreatingProcess (waited)"], "with no task change before it")
        // As a real log has them (2026-09 to 2026-10).
        XCTAssertEqual(shown([#"changed task to SynchronizingCloud with """#,
                              #"waiting for user response to SynchronizingCloud "pendingcloudsessions""#,
                              #"continues with user response "IgnorePendingCloudSessions""#,
                              #"changed task to SynchronizingStats with """#]),
                       ["SynchronizingCloud answered IgnorePendingCloudSessions", "SynchronizingStats"])
        XCTAssertEqual(shown([#"changed task to KickingOtherSession with """#,
                              #"waiting for user response to KickingOtherSession "Forza Horizon 6""#]),
                       ["waits on KickingOtherSession"], "a wait with no answer is where the launch stood")
        XCTAssertEqual(shown([#"continues with user response "KickOtherSession""#]), ["answered KickOtherSession"])
    }

    /// A launch's line ends with the time Steam last wrote of it, when that is not its first.
    func testTheLastLineTimeEndsTheLine() {
        func line(_ first: String, _ last: String) -> String? {
            let launch = SteamGameAction.Launch(stamp: first, lastStamp: last, appID: 976730, actionID: 2,
                                                steps: [.changedTask("ShowLaunchOption"), .waiting("ShowLaunchOption")])
            return SteamGameAction.summary(launch, maxSteps: 12) { _ in true }
        }
        XCTAssertEqual(line("2026-12-20 21:02:55", "2026-12-20 21:02:55"),
                       "2026-12-20 21:02:55 AppID 976730, ActionID 2: waits on ShowLaunchOption")
        XCTAssertEqual(line("2026-12-20 21:02:55", "2026-12-20 22:10:03"),
                       "2026-12-20 21:02:55 AppID 976730, ActionID 2: waits on ShowLaunchOption (last 22:10:03)")
        XCTAssertEqual(line("2026-12-20 23:59:58", "2026-12-21 00:00:01"),
                       "2026-12-20 23:59:58 AppID 976730, ActionID 2: waits on ShowLaunchOption (last 2026-12-21 00:00:01)",
                       "the whole stamp once the day changed")
    }

    /// The order is by each launch's newest line, and it decides which launches a report keeps. A
    /// launch Steam stopped at the launch option chooser, answered after newer launches of other
    /// games had run, is the one a report is about.
    func testALaunchThatWritesAfterNewerOnesCompleteComesLast() throws {
        let chooser = action(976730, 1, "2026-12-20 21:00:00", Array(throughToTheGame.prefix(6))
                             + [#"changed task to ShowLaunchOption with """#, #"waiting for user response to ShowLaunchOption """#])
        let lines = chooser
            + action(22380, 2, "2026-12-20 21:01:00", throughToTheGame)
            + action(10, 3, "2026-12-20 21:02:00", throughToTheGame)
            + action(20, 4, "2026-12-20 21:03:00", throughToTheGame)
            + action(976730, 1, "2026-12-20 21:05:00", [#"continues with user response "ShowLaunchOption""#]
                     + Array(throughToTheGame.suffix(7)))
        XCTAssertEqual(SteamGameAction.launches(lines: lines).map(\.appID), [22380, 10, 20, 976730])
        let section = try XCTUnwrap(BugReport.steamLaunchSection(consoleLog: lines.joined(separator: "\r\n"), reportedAt: reportedAt))
        let shown = section.components(separatedBy: "\n").dropFirst()
        XCTAssertEqual(shown.map { $0.components(separatedBy: ": ").first },
                       ["2026-12-20 21:02:00 AppID 10, ActionID 3", "2026-12-20 21:03:00 AppID 20, ActionID 4",
                        "2026-12-20 21:00:00 AppID 976730, ActionID 1"], section)
        XCTAssertTrue(shown.last?.hasSuffix("ShowLaunchOption (waited), SiteLicenseSeatCheckout, DelayLaunch, "
                                            + "CreatingProcess (waited), WaitingGameWindow, Completed (last 21:05:00)") == true, section)
    }

    func testFailuresAndAnswersAreKeptShort() {
        XCTAssertEqual(SteamGameAction.step(#" : LaunchApp failed with AppError_5 with """#), .other("failed with AppError_5"))
        XCTAssertEqual(SteamGameAction.step(#" : LaunchApp continues with user response "KickOtherSession""#), .answered("KickOtherSession"))
        XCTAssertEqual(SteamGameAction.step(#" : LaunchApp waiting for user response to KickingOtherSession "Some Game""#),
                       .waiting("KickingOtherSession"))
        let long = SteamGameAction.Step.other(String(repeating: "x", count: 200)).text
        XCTAssertEqual(long.count, SteamGameAction.Step.maxOtherCharacters + 1)
        XCTAssertTrue(long.hasSuffix("…"))
    }

    /// Of five long launches the section shows at most the newest three, newest last, within its
    /// budget, each with its last 12 steps at most and a … for the steps left out.
    func testTheSectionStaysSmall() throws {
        var lines: [String] = []
        for (n, app) in [10, 20, 30, 40, 50].enumerated() {
            lines += action(app, n + 1, "2026-12-20 1\(n):00:00", throughToTheGame + throughToTheGame)
        }
        let section = try XCTUnwrap(BugReport.steamLaunchSection(consoleLog: lines.joined(separator: "\n"), reportedAt: reportedAt))
        XCTAssertLessThanOrEqual(BugReport.queryLength(section), BugReport.maxSteamSectionEncodedCharacters)
        let shown = section.components(separatedBy: "\n").dropFirst()
        XCTAssertFalse(section.contains("AppID 10,") || section.contains("AppID 20,"), section)
        XCTAssertTrue(shown.last?.hasPrefix("2026-12-20 14:00:00 AppID 50, ActionID 5: …, ") == true, section)
        XCTAssertTrue(shown.last?.hasSuffix("WaitingGameWindow, Completed") == true)
        let steps = shown.last?.components(separatedBy: ": ").last?.components(separatedBy: ", ")
        XCTAssertEqual(steps?.first, "…")
        XCTAssertEqual(steps?.count, BugReport.maxSteamSteps + 1, "the … and 12 steps")
    }

    func testTheSectionIsRedacted() throws {
        let line = action(22380, 1, "2026-12-20 20:01:31", ["failed to open \(NSHomeDirectory())/x"])
        let section = try XCTUnwrap(BugReport.steamLaunchSection(consoleLog: line.joined(separator: "\n"), reportedAt: reportedAt))
        XCTAssertFalse(section.contains(NSHomeDirectory()))
        XCTAssertTrue(section.contains("failed to open ~/x"), section)
    }

    func testOnlyTheTailIsReadAndItsCutLineIsLeftOut() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "hb-tail-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: file) }
        try "first line that is cut\r\nsecond\r\nthird\r\n".write(to: file, atomically: true, encoding: .utf8)
        let cut = try XCTUnwrap(SteamGameAction.tail(of: file, maxBytes: 20))
        XCTAssertEqual(cut.text, "second\r\nthird\r\n")
        XCTAssertFalse(cut.isWhole)
        let whole = try XCTUnwrap(SteamGameAction.tail(of: file, maxBytes: 1 << 10))
        XCTAssertEqual(whole.text, "first line that is cut\r\nsecond\r\nthird\r\n")
        XCTAssertTrue(whole.isWhole)
        XCTAssertNil(SteamGameAction.tail(of: file.appendingPathExtension("missing")))
    }

    /// Steam moved console_log.txt to console_log.previous.txt in the middle of a launch here, which
    /// wrote its steps up to DelayLaunch in the old file and the rest in the new one (2026-09-29).
    func testALaunchSplitBetweenTheTwoLogsReadsAsOne() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "hb steam rotated \(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let steam = root.appending(path: "drive_c/Program Files (x86)/Steam")
        let logs = steam.appending(path: "logs")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let previous = ["[2026-09-29 18:00:00] Client version: 1788652215"]
            + action(3314060, 5, "2026-09-29 18:05:00", throughToTheGame)
            + [#"[2026-09-29 19:29:42] ExecCommandLine: ""C:\Program Files (x86)\Steam\steam.exe" -applaunch 3347820""#]
            + action(3347820, 6, "2026-09-29 19:29:42", Array(throughToTheGame.prefix(8)))
        let current = action(3347820, 6, "2026-09-29 19:29:43", Array(throughToTheGame.suffix(5)))
        try previous.joined(separator: "\r\n").write(to: logs.appending(path: "console_log.previous.txt"), atomically: true, encoding: .utf8)
        let currentText = "\r\n\r\n" + current.joined(separator: "\r\n") + "\r\n"
        try currentText.write(to: logs.appending(path: "console_log.txt"), atomically: true, encoding: .utf8)
        let log = "# gin e bottle=Gaming renderer=dxvk\n# wine \(steam.path)/steam.exe -silent -applaunch 3347820\n"

        let section = try XCTUnwrap(BugReport.steamLaunchSection(forLog: log, reportedAt: reportedAt))
        XCTAssertEqual(section.components(separatedBy: "\n"), [
            "Steam's newest launches (Steam/logs/console_log.previous.txt and console_log.txt), report at 2026-12-20 22:10:03:",
            "2026-09-29 18:05:00 AppID 3314060, ActionID 5: " + throughToTheGameShown,
            "2026-09-29 19:29:42 AppID 3347820, ActionID 6: " + throughToTheGameShown + " (last 19:29:43)",
        ])

        // A new log read only in part leaves the old one out, since what lies between is unknown.
        let cut = try XCTUnwrap(BugReport.steamLaunchSection(forLog: log, reportedAt: reportedAt, maxBytes: currentText.utf8.count - 1))
        XCTAssertEqual(cut, "Steam's newest launches (Steam/logs/console_log.txt), report at 2026-12-20 22:10:03:\n"
                       + "2026-09-29 19:29:43 AppID 3347820, ActionID 6: CreatingProcess (waited), WaitingGameWindow, Completed")

        // Three launches in the new log are enough, and the old one is not read.
        let three = current + action(10, 7, "2026-09-29 20:00:00", throughToTheGame) + action(20, 8, "2026-09-29 21:00:00", throughToTheGame)
        try three.joined(separator: "\r\n").write(to: logs.appending(path: "console_log.txt"), atomically: true, encoding: .utf8)
        let newOnly = try XCTUnwrap(BugReport.steamLaunchSection(forLog: log, reportedAt: reportedAt))
        XCTAssertTrue(newOnly.hasPrefix("Steam's newest launches (Steam/logs/console_log.txt), report at 2026-12-20 22:10:03:\n"), newOnly)
        XCTAssertFalse(newOnly.contains("3314060"), newOnly)
        XCTAssertTrue(newOnly.contains("2026-09-29 19:29:43 AppID 3347820, ActionID 6: CreatingProcess (waited)"), newOnly)
    }

    /// The budget is the length the URL query gives the section. A space takes three characters
    /// there and a letter outside ASCII six to twelve, so a budget of characters let a section of a
    /// log in another script pass the room it was given several times over.
    func testTheBudgetIsTheEncodedLength() throws {
        XCTAssertEqual(BugReport.queryLength("a b,c:(d)"), 11)
        XCTAssertEqual(BugReport.queryLength("é"), 6)
        XCTAssertEqual(BugReport.queryLength("…\n"), 12)
        XCTAssertEqual(BugReport.queryLength("日本"), 18)

        var lines: [String] = []
        for (n, app) in [10, 20, 30, 40, 50].enumerated() {
            let words = ["ゲームを開けませんでした", "Überprüfung der Spieldateien fehlgeschlagen", "无法启动游戏进程", "échec de la synchronisation"]
            lines += action(app, n + 1, "2026-12-20 1\(n):00:00", Array(throughToTheGame.prefix(3)) + words.map { "\($0) \(app) with \"\"" })
        }
        let budget = BugReport.maxSteamSectionEncodedCharacters
        let whole = SteamGameAction.launches(lines: lines).suffix(BugReport.maxSteamLaunches)
            .compactMap { SteamGameAction.summary($0, maxSteps: BugReport.maxSteamSteps) { _ in true } }
            .joined(separator: "\n")
        XCTAssertLessThan(whole.count, budget, "counted in characters the three launches fit whole")
        XCTAssertGreaterThan(BugReport.queryLength(whole), budget, "but the URL takes far more, or this test is vacuous")
        let section = try XCTUnwrap(BugReport.steamLaunchSection(consoleLog: lines.joined(separator: "\n"), reportedAt: reportedAt))
        XCTAssertLessThanOrEqual(BugReport.queryLength(section), budget, section)
        XCTAssertTrue(section.hasSuffix("échec de la synchronisation 50"), section)
    }

    /// The digest is cut to fit and the section after it is not.
    func testTheLogFieldCutsTheDigestAndKeepsTheSection() {
        let digest = (0..<400).map { "digest line \($0)" }.joined(separator: "\n")
        let kept = "\n\nSteam's newest launches (Steam/logs/console_log.txt), report at 2026-12-20 22:10:03:\n"
            + "2026-12-20 21:02:55 AppID 976730, ActionID 2: waits on ShowLaunchOption (last 21:02:56)"
        let field = BugReport.logField(digest: digest, kept: kept) { $0.count <= 2000 }
        XCTAssertLessThanOrEqual(field.count, 2000)
        XCTAssertTrue(field.hasSuffix(kept))
        let cut = String(field.dropLast(kept.count))
        XCTAssertLessThan(cut.count, digest.count)
        XCTAssertTrue(cut.hasPrefix("digest line 0\ndigest line 1\n"), "the head stays")
        XCTAssertTrue(cut.hasSuffix("digest line 398\ndigest line 399"), "and so does the end")
        XCTAssertTrue(cut.contains("digest lines dropped"))
        XCTAssertEqual(BugReport.logField(digest: digest, kept: kept) { _ in true }, digest + kept, "a field that fits is left whole")
    }

    /// The section is kept whole while a long digest shrinks to fit the URL.
    func testTheSectionSurvivesTheURLShrinking() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "hb report steam \(UUID().uuidString)")
        let paths = HighballPaths(home: home)
        try paths.ensure()
        defer { try? FileManager.default.removeItem(at: home) }
        let steam = paths.bottles.appending(path: "My Games/drive_c/Program Files (x86)/Steam")
        try FileManager.default.createDirectory(at: steam.appending(path: "logs"), withIntermediateDirectories: true)
        let console = clientThenAnotherGame.joined(separator: "\r\n")
        try console.write(to: steam.appending(path: "logs/console_log.txt"), atomically: true, encoding: .utf8)
        let noisy = (0..<3000).map { "0a0b:err:module:import_dll Library FOO\($0).dll (which is needed by L\"C:\\\\windows\\\\system32\\\\x\($0).dll\") not found" }
        let log = (["# gin E bottle=My Games renderer=dxvk", "# wine \(steam.path)/steam.exe -silent -applaunch 22380",
                    "info:  Game: FalloutNV.exe"] + noisy + ["# exit=0 (ok) after 3600s"]).joined(separator: "\n")
        try log.write(to: paths.logs.appending(path: "2026-12-20T200131Z-My Games-steam.exe.log"), atomically: true, encoding: .utf8)

        let now = Date(timeIntervalSince1970: 1_797_804_603)
        let url = BugReport.url(version: "0.10.33", paths: paths, samplingLiveGames: false, now: now)
        XCTAssertLessThanOrEqual(url.absoluteString.count, BugReport.maxURLCharacters)
        let body = url.absoluteString.removingPercentEncoding ?? ""
        let digest = BugReport.digest(log)
        XCTAssertGreaterThan(digest.count, BugReport.maxURLCharacters, "the digest must be too long for the URL, or this test is vacuous")
        XCTAssertFalse(body.contains(digest), "and the report must have shrunk it")
        let section = try XCTUnwrap(BugReport.steamLaunchSection(consoleLog: console, reportedAt: SteamGameAction.stamp(at: now)))
        XCTAssertTrue(body.contains(section), "the whole section must be in the report")
        XCTAssertTrue(body.contains("report at \(SteamGameAction.stamp(at: now)):"), "with the report's time")
        XCTAssertTrue(body.contains("AppID 976730, ActionID 2"))
        XCTAssertTrue(body.contains("# exit=0 (ok)"), "the digest keeps its end")
    }
}
