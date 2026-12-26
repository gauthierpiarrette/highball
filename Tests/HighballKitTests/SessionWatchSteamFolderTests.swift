import XCTest
@testable import HighballKit

/// highball#629: Play waited six minutes for ReBlade: The Death Spiral Demo (app 4513800) while it
/// ran, three times in a row, then gave up. Steam installs that demo in a folder named in Chinese
/// (its installdir is "蝼蚁之城 Demo", read from Steam's app info on 2026-12-26), and the wait looks
/// for that folder in the text of `ps axww`. An app started from Finder or the Dock has no LANG, and
/// ps in the C locale prints every byte outside ASCII as an escape, so on 0.10.24 the folder never
/// appeared in the listing whatever the game did. The same cause as the Sense demo (highball#879),
/// fixed in 0.10.31 by `SessionWatch.psEnvironment`.
final class SessionWatchSteamFolderTests: XCTestCase {
    static let installdir = "蝼蚁之城 Demo"
    /// The command line Steam gives the game, which Wine shows in ps.
    static let commandLine = #"C:\Program Files (x86)\Steam\steamapps\common\蝼蚁之城 Demo\ReBlade The Death Spiral.exe"#

    /// A process whose ps line carries the game's command line. A lone command would be exec'd and
    /// drop the extra argument, so the shell runs two.
    private func gameLikeProcess() throws -> Process {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sh")
        child.arguments = ["-c", "sleep 10; true", Self.commandLine]
        try child.run()
        usleep(200_000)
        return child
    }

    /// The test process is put in the C locale, as an app started from Finder is.
    private func inCLocale<T>(_ body: () throws -> T) rethrows -> T {
        let saved = ProcessInfo.processInfo.environment["LC_ALL"]
        setenv("LC_ALL", "C", 1)
        defer { if let saved { setenv("LC_ALL", saved, 1) } else { unsetenv("LC_ALL") } }
        return try body()
    }

    /// What Play's Steam wait does: markers from the appmanifest's installdir against the process
    /// list. Fails while the process list is read in the app's own locale.
    func testPlaySeesASteamGameWhoseFolderIsNamedInChinese() throws {
        let child = try gameLikeProcess()
        defer { child.terminate() }
        let markers = SessionWatch.markers(installdir: Self.installdir)
        let listing = inCLocale { SessionWatch.currentProcessList() }
        XCTAssertTrue(SessionWatch.isAlive(markers: markers, ps: listing),
                      "the wait never sees the game, as on 0.10.24")
        // The session that follows learns the program's name from the same listing (PR #715).
        let session = GameSession(title: "ReBlade: The Death Spiral Demo", bottleName: "Games", appid: 4513800, markers: markers)
        XCTAssertEqual(SessionWatch.programNames(session, ps: listing), ["reblade the death spiral.exe"])
        XCTAssertTrue(SessionWatch.isAlive(session, names: ["reblade the death spiral.exe"], ps: listing))
    }

    /// The 0.10.24 reading, kept as a control: `currentProcessList` was
    /// `Shell.capture("/bin/ps", ["axww"])` with the app's own environment. In the C locale the
    /// folder comes out escaped and no marker matches, however long the wait.
    func testTheListingWithoutALocaleNeverShowsTheFolder() throws {
        let child = try gameLikeProcess()
        defer { child.terminate() }
        let markers = SessionWatch.markers(installdir: Self.installdir)
        let listing = try inCLocale { try Shell.capture("/bin/ps", ["axww"]) }
        let line = listing.split(whereSeparator: \.isNewline).first { $0.contains("ReBlade The Death Spiral.exe") }
        XCTAssertNotNil(line, "the process is listed")
        // A ps that prints UTF-8 even in the C locale has nothing to show here.
        guard line?.contains("蝼蚁之城") == false else { throw XCTSkip("this ps prints the folder as UTF-8 in the C locale") }
        XCTAssertTrue(line?.contains(#"steamapps\common\M-"#) == true, "its folder is printed as escapes: \(line ?? "")")
        XCTAssertFalse(SessionWatch.isAlive(markers: markers, ps: listing))
    }
}
