import XCTest
@testable import HighballKit

final class SteamGameActionTests: XCTestCase {
    /// Real lines from a bottle's console_log.txt, 2026-09-10 (Red Dead Redemption 2) and
    /// 2026-09-05 (a launch that went all the way through).
    private let eula = [
        #"[2026-09-10 02:42:04] GameAction [AppID 1174180, ActionID 1] : LaunchApp changed task to ShowEula with """#,
        #"[2026-09-10 02:42:04] GameAction [AppID 1174180, ActionID 1] : LaunchApp waiting for user response to ShowEula """#,
    ]
    private let completed = [
        #"[2026-09-05 06:08:57] GameAction [AppID 3240220, ActionID 2] : LaunchApp changed task to ShowInterstitials with """#,
        #"[2026-09-05 06:08:57] GameAction [AppID 3240220, ActionID 2] : LaunchApp waiting for user response to ShowInterstitials """#,
        #"[2026-09-05 06:08:57] GameAction [AppID 3240220, ActionID 2] : LaunchApp continues with user response "ShowInterstitials""#,
        #"[2026-09-05 06:08:57] GameAction [AppID 3240220, ActionID 2] : LaunchApp changed task to CreatingProcess with """#,
        #"[2026-09-05 06:08:57] GameAction [AppID 3240220, ActionID 2] : LaunchApp changed task to Completed with """#,
    ]

    /// A launch's lines as Steam writes them, all at one time.
    private func action(_ app: Int, _ id: Int, _ stamp: String, _ says: [String]) -> [String] {
        says.map { "[\(stamp)] GameAction [AppID \(app), ActionID \(id)] : LaunchApp \($0)" }
    }

    private let throughToTheGame = [
        #"changed task to CheckShaderDepotManifest with """#,
        #"changed task to ShowInterstitials with """#,
        #"waiting for user response to ShowInterstitials """#,
        #"continues with user response "ShowInterstitials""#,
        #"changed task to CreatingProcess with """#,
        #"waiting for user response to CreatingProcess """#,
        #"continues with user response "CreatingProcess""#,
        #"changed task to WaitingGameWindow with """#,
        #"changed task to Completed with """#,
    ]

    private func at(_ s: String) -> Date { SteamGameAction.timestamp("[\(s)] x")! }

    /// Every wait that stands, newest first.
    private func waits(_ lines: [String], at now: String) -> [SteamGameAction.Pending] {
        SteamGameAction.pending(lines: lines, now: at(now))
    }

    /// The newest wait that stands.
    private func pending(_ lines: [String], at now: String) -> SteamGameAction.Pending? {
        waits(lines, at: now).first
    }

    func testParsesAppAndActionAndTask() {
        let line = SteamGameAction.parse(eula[1])
        XCTAssertEqual(line?.appID, 1174180)
        XCTAssertEqual(line?.actionID, 1)
        XCTAssertEqual(line?.step, .waiting("ShowEula"))
        XCTAssertEqual(SteamGameAction.parse(eula[0])?.step, .changedTask("ShowEula"))
    }

    func testStandingWaitIsReported() {
        let p = pending(eula, at: "2026-09-10 02:43:00")
        XCTAssertEqual(p?.appID, 1174180)
        XCTAssertEqual(p?.task, "ShowEula")
        XCTAssertEqual(p?.actionID, 1)
        XCTAssertEqual(p?.since, at("2026-09-10 02:42:04"), "since is the wait line's own time")
    }

    /// highball#74: a licence agreement is reported once it has stood 10 s.
    func testFreshWaitIsGivenTimeToResolveItself() {
        XCTAssertNil(pending(eula, at: "2026-09-10 02:42:05"))
        XCTAssertNil(pending(eula, at: "2026-09-10 02:42:13"))
        XCTAssertEqual(pending(eula, at: "2026-09-10 02:42:14")?.task, "ShowEula")
    }

    func testAnsweredWaitIsNotReported() {
        XCTAssertNil(pending(completed, at: "2026-09-05 06:09:30"), "the launch went on past the wait")
        XCTAssertNil(pending(completed, at: "2026-09-05 07:00:00"))
    }

    /// The old rule judged only the newest GameAction line of the log, so a line of any other
    /// launch hid a dialog that still stood. Another game launched while the licence agreement
    /// was up must not answer it.
    func testAWaitStillStandsWhileAnotherGameLaunches() {
        let lines = eula + action(3240220, 2, "2026-09-10 02:42:20", throughToTheGame)
        let p = pending(lines, at: "2026-09-10 02:42:30")
        XCTAssertEqual(p?.appID, 1174180)
        XCTAssertEqual(p?.task, "ShowEula")
        XCTAssertEqual(p?.since, at("2026-09-10 02:42:04"))
    }

    /// The one relaunch made while a wait stood in a real log went through without the wait
    /// (AppID 3224770, its licence agreement at 22:09:06 and the relaunch at 22:20:52, 2026-09-19).
    func testANewerLaunchOfTheSameGameEndsAnEarlierWait() {
        let relaunch = action(1174180, 2, "2026-09-10 02:43:10", throughToTheGame)
        XCTAssertNil(pending(eula + relaunch, at: "2026-09-10 02:43:30"))
        let stoppedAgain = action(1174180, 2, "2026-09-10 02:43:10", [#"changed task to ShowEula with """#,
                                                                       #"waiting for user response to ShowEula """#])
        let p = pending(eula + stoppedAgain, at: "2026-09-10 02:43:30")
        XCTAssertEqual(p?.actionID, 2, "the relaunch's own wait is the one that stands")
        XCTAssertEqual(p?.since, at("2026-09-10 02:43:10"))
    }

    /// Only a launch of the same game that began after the wait ends it. One that began before
    /// the wait, while the first launch was still on its way to its dialog, does not. Two launches
    /// of one game overlapping like this were never seen in a real log, so this pins the rule.
    func testALaunchOfTheSameGameThatBeganBeforeTheWaitDoesNotEndIt() {
        let lines = action(1174180, 1, "2026-09-10 02:42:00", [#"changed task to CheckShaderDepotManifest with """#])
            + action(1174180, 2, "2026-09-10 02:42:02", [#"changed task to CheckShaderDepotManifest with """#])
            + eula
        let p = pending(lines, at: "2026-09-10 02:42:30")
        XCTAssertEqual(p?.actionID, 1)
        XCTAssertEqual(p?.task, "ShowEula")
        // A launch that began before the wait and writes after it is still not a relaunch that ends it.
        let goesOn = lines + action(1174180, 2, "2026-09-10 02:42:06", [#"changed task to ShowInterstitials with """#])
        let q = pending(goesOn, at: "2026-09-10 02:42:30")
        XCTAssertEqual(q?.actionID, 1, "a launch that began before the wait does not end it by writing after it")
        XCTAssertEqual(q?.task, "ShowEula")
    }

    /// Steam numbers its actions from 1 again at each client start, and the client that asked is
    /// gone. Of the 15 waits that got no answer line in a real Steam's two console logs, 14 ended
    /// this way (the 15th, a licence agreement, at a relaunch of its game), and the
    /// old rule kept such a wait the log's newest line for up to 1686 s (2026-10-07).
    func testAClientStartEndsTheWaitsBeforeIt() {
        let restart = ["[2026-09-10 02:42:30] Client version: 1788652215"]
        XCTAssertNil(pending(eula + restart, at: "2026-09-10 02:42:40"))
        let start = ["[2026-09-10 02:41:57] Client version: 1788652215"]
        XCTAssertEqual(pending(start + eula, at: "2026-09-10 02:42:40")?.task, "ShowEula",
                       "a wait after the newest client start stands")
        // The newest client start counts, not the first one the lines hold. A 256 KB tail of a
        // real console_log.txt held 59 client starts (2026-12-26).
        XCTAssertNil(pending(start + eula + restart, at: "2026-09-10 02:42:40"),
                     "a client start after the wait ends it, though another came before it")
    }

    func testAWaitOlderThanTheMaxAgeIsOver() {
        XCTAssertEqual(SteamGameAction.maxAge, 600)
        XCTAssertEqual(pending(eula, at: "2026-09-10 02:52:04")?.task, "ShowEula", "600 s")
        XCTAssertNil(pending(eula, at: "2026-09-10 02:52:05"), "601 s")
    }

    /// When two waits stand, both come back, the newer first, so the app can mention the older
    /// one once it has mentioned the newer. Once the newer is answered the older one is alone.
    func testEveryStandingWaitIsReturnedNewestFirst() {
        let kick = action(319510, 1, "2026-09-10 02:42:10", [#"changed task to KickingOtherSession with """#,
                                                             #"waiting for user response to KickingOtherSession "Among Us""#])
        XCTAssertEqual(waits(eula + kick, at: "2026-09-10 02:42:40").map(\.appID), [319510, 1174180])
        let answered = action(319510, 1, "2026-09-10 02:42:35", [#"continues with user response "KickOtherSession""#])
        XCTAssertEqual(waits(eula + kick + answered, at: "2026-09-10 02:42:40").map(\.appID), [1174180])
        XCTAssertEqual(waits(eula + kick, at: "2026-09-10 02:42:16").map(\.appID), [1174180],
                       "the newer wait has not stood 10 s yet, the older one has")
        // Each wait keeps its own patience: an interstitial that has stood 134 s comes back behind
        // a newer licence agreement that has stood 10 s.
        let interstitial = action(100, 1, "2026-09-10 02:40:00", [#"changed task to ShowInterstitials with """#,
                                                                  #"waiting for user response to ShowInterstitials """#])
        XCTAssertEqual(waits(interstitial + eula, at: "2026-09-10 02:42:14").map(\.task), ["ShowEula", "ShowInterstitials"])
    }

    /// The real false notice of 2026-12-25 (Five Nights at Freddy's, 319510): just after a client
    /// start, while Steam's window was still loading, Steam answered its own ShowInterstitials wait
    /// only after 58 s and its CreatingProcess wait after 22 s. Nobody had to do anything.
    func testSteamsOwnSlowWaitsJustAfterAClientStartAreNotReported() {
        let start = [
            "[2026-12-25 06:14:16] Client version: 1797911173",
            "[2026-12-25 06:14:40] Console Log Start",
            "[2026-12-25 06:15:10] System startup time: 54.66 seconds",
            #"[2026-12-25 06:15:44] ExecCommandLine: ""C:\Program Files (x86)\Steam\steam.exe" -applaunch 319510""#,
        ]
        let interstitials = start
            + action(319510, 1, "2026-12-25 06:15:44", [#"changed task to CheckShaderDepotManifest with """#])
            + action(319510, 1, "2026-12-25 06:15:55", [#"changed task to ShowInterstitials with """#,
                                                        #"waiting for user response to ShowInterstitials """#])
            + ["[2026-12-25 06:16:16] STARTUP main window never reported drawn, fallback treated it as painted at +130561ms after launch"]
        XCTAssertNil(pending(interstitials, at: "2026-12-25 06:16:12"), "the old rule's notice came here, 17 s in")
        XCTAssertNil(pending(interstitials, at: "2026-12-25 06:16:52"), "57 s, a second before Steam answered it")
        let creating = interstitials
            + action(319510, 1, "2026-12-25 06:16:53", [#"continues with user response "ShowInterstitials""#,
                                                        #"changed task to CreatingProcess with """#,
                                                        #"waiting for user response to CreatingProcess """#])
        XCTAssertNil(pending(creating, at: "2026-12-25 06:17:08"), "the old rule's second notice, 15 s in")
        XCTAssertNil(pending(creating, at: "2026-12-25 06:17:14"))
        // An interstitial that stands 2 minutes is still reported.
        XCTAssertNil(pending(interstitials, at: "2026-12-25 06:17:54"))
        XCTAssertEqual(pending(interstitials, at: "2026-12-25 06:17:55")?.task, "ShowInterstitials")
    }

    func testPatienceIsByTask() {
        for task in ["ShowInterstitials", "CreatingProcess"] {
            XCTAssertEqual(SteamGameAction.patience(for: task), 120, task)
        }
        for task in ["ShowEula", "ShowLaunchOption", "KickingOtherSession", "SynchronizingCloud", "SomethingNew"] {
            XCTAssertEqual(SteamGameAction.patience(for: task), 10, task)
        }
        // A real one (Among Us, 2026-09-30), its argument the game playing in another session.
        let kick = action(319510, 1, "2026-09-30 18:07:24", [#"changed task to KickingOtherSession with """#,
                                                             #"waiting for user response to KickingOtherSession "Among Us""#])
        XCTAssertNil(pending(kick, at: "2026-09-30 18:07:33"))
        XCTAssertEqual(pending(kick, at: "2026-09-30 18:07:34")?.task, "KickingOtherSession")
    }

    /// Steam restarted between two waits of AppID 3314060, ActionID 1 on KickingOtherSession
    /// (2026-10-07 01:10:11 and 01:49:39). Keyed on the AppID, ActionID and task alone the second
    /// was never mentioned. The wait's own time tells them apart, and one wait read at two polls
    /// keeps its key.
    func testTheKeyTellsAWaitAfterARestartFromTheFirst() throws {
        let says = [#"changed task to KickingOtherSession with """#,
                    #"waiting for user response to KickingOtherSession "Forza Horizon 6""#]
        let first = ["[2026-10-07 01:09:50] Client version: 1788652215"] + action(3314060, 1, "2026-10-07 01:10:11", says)
        let second = first + ["[2026-10-07 01:13:26] Client version: 1788652215",
                              "[2026-10-07 01:49:07] Client version: 1788652215"]
            + action(3314060, 1, "2026-10-07 01:49:39", says)
        let a = try XCTUnwrap(pending(first, at: "2026-10-07 01:10:30"))
        let b = try XCTUnwrap(pending(second, at: "2026-10-07 01:49:50"))
        XCTAssertEqual([a.appID, a.actionID], [b.appID, b.actionID])
        XCTAssertEqual(a.task, b.task)
        XCTAssertNotEqual(a.key, b.key)
        XCTAssertEqual(a.key, try XCTUnwrap(pending(first, at: "2026-10-07 01:11:00")).key)
    }

    func testNonGameActionNoiseIsIgnored() {
        let noise = [
            "[2026-09-10 02:42:06] SSGL: UI mode (0->7)",
            "[2026-09-10 02:42:07] STARTUP SlowJSMethodCall Apps.ContinueGameAction took 180 ms",
            "",
        ]
        XCTAssertEqual(SteamGameAction.pending(lines: noise, now: at("2026-09-10 02:43:00")), [])
        XCTAssertEqual(pending(eula + noise, at: "2026-09-10 02:43:00")?.task, "ShowEula",
                       "noise after the wait does not answer it")
    }

    // MARK: - Reading the log

    private func steamRoot(log: Data, previous: Data? = nil) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: "hb steam wait \(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appending(path: "logs"), withIntermediateDirectories: true)
        try log.write(to: root.appending(path: "logs/console_log.txt"))
        try previous?.write(to: root.appending(path: "logs/console_log.previous.txt"))
        return root
    }

    private func crlf(_ lines: [String]) -> Data { Data(lines.map { $0 + "\r\n" }.joined().utf8) }

    /// The whole file used to be read as UTF-8, and one byte that is not UTF-8 anywhere in it hid
    /// every wait until Steam moved the file aside.
    func testAByteThatIsNotUTF8DoesNotBlindTheWatch() throws {
        var log = crlf(["[2026-09-10 02:41:57] Client version: 1788652215"])
        log.append(contentsOf: Array("[2026-09-10 02:41:58] Loaded a name ".utf8) + [0xFF, 0xFE, 0x0D, 0x0A])
        log.append(crlf(eula))
        let root = try steamRoot(log: log)
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertNil(String(data: log, encoding: .utf8), "the file is not valid UTF-8")
        XCTAssertEqual(SteamGameAction.pending(steamRoot: root, now: at("2026-09-10 02:43:00")).first?.task, "ShowEula")
    }

    /// The 8 s poll reads the log's last 256 KB, not the whole growing file, and the line its cut
    /// lands in is left out.
    func testOnlyTheNewestPartOfTheLogIsRead() throws {
        let filler = (0..<4000).map { "[2026-09-10 02:42:04] SSGL: a line of the log that says nothing of a launch \($0)" }
        XCTAssertGreaterThan(crlf(filler).count, SteamGameAction.maxConsoleTailBytes)
        let now = at("2026-09-10 02:43:00")

        let waitAtTheEnd = try steamRoot(log: crlf(filler + eula))
        defer { try? FileManager.default.removeItem(at: waitAtTheEnd) }
        XCTAssertEqual(SteamGameAction.pending(steamRoot: waitAtTheEnd, now: now).first?.task, "ShowEula")

        let waitPastTheTail = try steamRoot(log: crlf(eula + filler))
        defer { try? FileManager.default.removeItem(at: waitPastTheTail) }
        XCTAssertEqual(SteamGameAction.pending(steamRoot: waitPastTheTail, now: now), [],
                       "the wait is in the part of the file that is not read")

        XCTAssertEqual(SteamGameAction.pending(steamRoot: waitAtTheEnd.appending(path: "missing"), now: now), [])
    }

    /// Steam moved console_log.txt aside in the middle of a launch (2026-09-29 19:29:43, the new
    /// file opening with two empty lines). A wait standing then is in console_log.previous.txt
    /// alone, and it still stands until its launch goes on or a client start comes in the new file.
    func testAWaitStillStandsWhenSteamMovesTheLogAside() throws {
        let previous = crlf(["[2026-09-10 02:41:57] Client version: 1788652215"] + eula)
        let now = at("2026-09-10 02:42:30")

        let justMoved = try steamRoot(log: crlf(["", ""]), previous: previous)
        defer { try? FileManager.default.removeItem(at: justMoved) }
        XCTAssertEqual(SteamGameAction.pending(steamRoot: justMoved, now: now).first?.task, "ShowEula")

        let wrote = try steamRoot(log: crlf(["", "", "[2026-09-10 02:42:20] SSGL: UI mode (0->7)"]), previous: previous)
        defer { try? FileManager.default.removeItem(at: wrote) }
        XCTAssertEqual(SteamGameAction.pending(steamRoot: wrote, now: now).first?.task, "ShowEula")

        // The launch went on in the new file, as the real one did with CreatingProcess.
        let wentOn = try steamRoot(log: crlf(["", ""] + action(1174180, 1, "2026-09-10 02:42:20", [#"changed task to CreatingProcess with """#])),
                                   previous: previous)
        defer { try? FileManager.default.removeItem(at: wentOn) }
        XCTAssertEqual(SteamGameAction.pending(steamRoot: wentOn, now: now), [], "the previous file goes in front of the new one")

        let restarted = try steamRoot(log: crlf(["", "", "[2026-09-10 02:42:20] Client version: 1788652215"]), previous: previous)
        defer { try? FileManager.default.removeItem(at: restarted) }
        XCTAssertEqual(SteamGameAction.pending(steamRoot: restarted, now: now), [])
    }

    /// The previous file goes in front only of a current file read whole: a client start in the
    /// part of a long file that is not read still ends the waits of the previous file.
    func testThePreviousLogIsJoinedOnlyToACurrentLogReadWhole() throws {
        let previous = crlf(["[2026-09-10 02:41:57] Client version: 1788652215"] + eula)
        let filler = (0..<4000).map { "[2026-09-10 02:42:06] SSGL: a line of the log that says nothing of a launch \($0)" }
        let log = crlf(["[2026-09-10 02:42:05] Client version: 1788652215"] + filler)
        XCTAssertGreaterThan(log.count, SteamGameAction.maxConsoleTailBytes)
        let root = try steamRoot(log: log, previous: previous)
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertEqual(SteamGameAction.pending(steamRoot: root, now: at("2026-09-10 02:43:00")), [])
    }

    /// The previous file can hold a wait that still counts only while the current one has no
    /// client start and began no more than `maxAge` ago, and only then is it read.
    func testWhenThePreviousLogCanStillCount() {
        let goesOn = { (lines: [String], now: String) in SteamGameAction.goesOnFromPrevious(lines, now: self.at(now)) }
        XCTAssertTrue(goesOn([], "2026-09-29 19:29:43"))
        XCTAssertTrue(goesOn(["", ""], "2026-09-29 19:29:43"), "just moved aside, nothing stamped yet")
        let moved = ["", "", #"[2026-09-29 19:29:43] GameAction [AppID 3347820, ActionID 6] : LaunchApp changed task to CreatingProcess with """#]
        XCTAssertTrue(goesOn(moved, "2026-09-29 19:30:00"))
        XCTAssertTrue(goesOn(moved, "2026-09-29 19:39:43"), "600 s")
        XCTAssertFalse(goesOn(moved, "2026-09-29 19:39:44"), "601 s, every wait of the previous file is older than maxAge")
        XCTAssertFalse(goesOn(moved + ["[2026-09-29 19:30:10] Client version: 1788652215"], "2026-09-29 19:30:20"),
                       "a client start ends every action before it")
    }

    // MARK: - Messages

    func testMessageNamesTheLicenceForEula() {
        let p = SteamGameAction.Pending(appID: 1174180, task: "ShowEula", since: Date(), actionID: 1)
        XCTAssertEqual(SteamGameAction.message(for: p, name: "Red Dead Redemption 2"),
                       "Steam is waiting for you to accept the licence agreement for Red Dead Redemption 2. It is in the Steam window.")
        let other = SteamGameAction.Pending(appID: 1, task: "SomethingElse", since: Date(), actionID: 1)
        XCTAssertTrue(SteamGameAction.message(for: other, name: nil).contains("this game"))
    }

    /// highball#998: Halo MCC stopped at Steam's launch option chooser.
    func testMessageNamesTheLaunchOptionChooser() {
        let p = SteamGameAction.Pending(appID: 976730, task: "ShowLaunchOption", since: Date(), actionID: 2)
        XCTAssertEqual(SteamGameAction.message(for: p, name: "Halo: The Master Chief Collection"),
                       "Steam is waiting for you to choose how to start Halo: The Master Chief Collection. It is in the Steam window.")
    }
}
