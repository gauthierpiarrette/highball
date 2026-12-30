import XCTest
@testable import HighballKit

/// highball#978: a bug report showed the player's account name. The digest replaced the Unix home
/// with ~, but the launch header prints HB_D3D12_REAL through Wine's Z: drive, Wine's own lines
/// double the backslashes inside L"..." strings, and Wine names the Windows profile folder after
/// the account. Another report came from an account named "or", so the name is replaced only as a
/// whole path segment.
final class ReportRedactionTests: XCTestCase {
    private func redact(_ text: String, home: String = "/Users/name", user: String = "name") -> String {
        BugReport.redactHome(text, home: home, userName: user)
    }

    func testZDriveFormOfTheHomeHidesTheName() {
        XCTAssertEqual(redact(#"# HB_D3D12_REAL=Z:\Users\name\Library\Application Support\Highball\engines\e\apd12.dll"#),
                       #"# HB_D3D12_REAL=Z:\Users\~\Library\Application Support\Highball\engines\e\apd12.dll"#)
    }

    func testDoubledBackslashesInsideWineStringsHideTheName() {
        XCTAssertEqual(redact(#"0124:trace:module:load_dll looking for L"Z:\\Users\\name\\Library\\x.dll" in L"C:\\users\\name\\AppData""#),
                       #"0124:trace:module:load_dll looking for L"Z:\\Users\\~\\Library\\x.dll" in L"C:\\users\\~\\AppData""#)
    }

    func testTheWindowsProfileFolderHidesTheName() {
        XCTAssertEqual(redact(#"err: could not open C:\users\name\AppData\Local\Game\settings.ini"#),
                       #"err: could not open C:\users\~\AppData\Local\Game\settings.ini"#)
    }

    func testAnyDriveLetterOrNoneAndTheEndOfAPath() {
        XCTAssertEqual(redact(#"d:\Users\name"#), #"d:\Users\~"#)
        XCTAssertEqual(redact(#"\??\unix\Users\name\Library"#), #"\??\unix\Users\~\Library"#)
        XCTAssertEqual(redact(#"profile "C:\users\name" ready"#), #"profile "C:\users\~" ready"#)
        XCTAssertEqual(redact(#"profile 'C:\users\name' ready"#), #"profile 'C:\users\~' ready"#)
        XCTAssertEqual(redact("home C:\\users\\name\tnext"), "home C:\\users\\~\tnext")
        XCTAssertEqual(redact(#"profile (C:\users\name), ready"#), #"profile (C:\users\~), ready"#)
    }

    func testATwoLetterNameIsReplacedOnlyAsAPathSegment() {
        let text = #"# HB_D3D12_REAL=Z:\Users\or\Library\x.dll for the error or a warning, information"#
        XCTAssertEqual(redact(text, home: "/Users/or", user: "or"),
                       #"# HB_D3D12_REAL=Z:\Users\~\Library\x.dll for the error or a warning, information"#)
    }

    func testANameThatPrefixesAnotherFolderLeavesThatFolderAlone() {
        let text = #"C:\users\or\AppData and C:\users\oracle\AppData and C:\users\or.old and C:\users\or-2"#
        XCTAssertEqual(redact(text, home: "/Users/or", user: "or"),
                       #"C:\users\~\AppData and C:\users\oracle\AppData and C:\users\or.old and C:\users\or-2"#)
    }

    func testCaseDifferencesMatch() {
        XCTAssertEqual(redact(#"c:\USERS\Name\appdata and Z:\users\NAME\Library"#),
                       #"c:\USERS\~\appdata and Z:\users\~\Library"#)
        XCTAssertEqual(redact(#"C:\users\gauthier\AppData"#, home: "/Users/Gauthier", user: "Gauthier"),
                       #"C:\users\~\AppData"#)
    }

    /// Wine's profile folder in its Unix spelling, as a launch header prints a program added under it, and Windows paths
    /// written with slashes. At 3849c98 only the backslash forms were redacted (the review of 0.10.33).
    func testForwardSlashFormsHideTheName() {
        XCTAssertEqual(redact("# wine /Users/name/Library/Application Support/Highball/bottles/Gaming/drive_c/users/name/AppData/Local/Amazon Games/App/Amazon Games.exe"),
                       "# wine ~/Library/Application Support/Highball/bottles/Gaming/drive_c/users/~/AppData/Local/Amazon Games/App/Amazon Games.exe")
        XCTAssertEqual(redact("err: C:/users/name/AppData/LocalLow/x and z:/users/NAME/Library/y and C://users//name//z"),
                       "err: C:/users/~/AppData/LocalLow/x and z:/users/~/Library/y and C://users//~//z")
        XCTAssertEqual(redact("profile /Volumes/Games/drive_c/users/name"), "profile /Volumes/Games/drive_c/users/~")
        // A two-letter name still only as a path segment, and a folder it prefixes stays.
        XCTAssertEqual(redact("drive_c/users/or/AppData for the error or a warning, drive_c/users/oracle and C:/users/or.old", home: "/Users/or", user: "or"),
                       "drive_c/users/~/AppData for the error or a warning, drive_c/users/oracle and C:/users/or.old")
        // Mixed separators are not one path.
        XCTAssertEqual(redact(#"C:\users/name"#), #"C:\users/name"#)
        // A path escaped twice, a JSON string inside JSON, with four backslashes each time.
        XCTAssertEqual(redact(#"{"log":"C:\\\\users\\\\name\\\\AppData"}"#), #"{"log":"C:\\\\users\\\\~\\\\AppData"}"#)
        XCTAssertEqual(redact(#"C:\\\\users\\\\oracle"#), #"C:\\\\users\\\\oracle"#)
    }

    /// This Mac's own account name in every form a report can carry it.
    func testThisMacsAccountNameIsHiddenInEveryForm() throws {
        let home = NSHomeDirectory()
        try XCTSkipUnless(home.hasPrefix("/Users/"), "the Windows forms are only seen under /Users")
        let name = (home as NSString).lastPathComponent
        let forms = [
            home + "/Library/x.log",
            "Z:" + home.replacingOccurrences(of: "/", with: "\\") + "\\Library\\x.dll",
            #"L"Z:\\Users\\"# + name + #"\\x.dll""#,
            #"C:\users\"# + NSUserName() + #"\AppData\Roaming"#,
            "/Volumes/x/bottles/Gaming/drive_c/users/" + NSUserName() + "/AppData/Local/x.exe",
            "C:/users/" + NSUserName() + "/AppData/LocalLow/x",
            "z:/users/" + name + "/Library/x",
        ]
        for form in forms {
            let out = BugReport.redactHome(form)
            for account in Set([name, NSUserName()]) {
                XCTAssertNil(out.range(of: "users[\\\\/]{1,2}" + NSRegularExpression.escapedPattern(for: account) + "(?![\\p{L}\\p{N}._-])",
                                       options: [.regularExpression, .caseInsensitive]), "\(form) -> \(out)")
            }
            XCTAssertTrue(out.contains("~"), out)
        }
    }

    func testTheUnixFormStillBecomesTilde() {
        XCTAssertEqual(redact("err: /Users/name/Library/Application Support/Highball/logs/x.log not found"),
                       "err: ~/Library/Application Support/Highball/logs/x.log not found")
    }

    func testTheLoginNameCountsWhenTheHomeFolderIsNamedOtherwise() {
        XCTAssertEqual(redact(#"Z:\Users\alice\Library and C:\users\bob\AppData"#, home: "/Users/alice", user: "bob"),
                       #"Z:\Users\~\Library and C:\users\~\AppData"#)
        XCTAssertEqual(BugReport.accountNames(home: "/Users/alice", userName: "Alice"), ["alice"],
                       "the same name in another case is one name")
        XCTAssertEqual(BugReport.accountNames(home: "/", userName: ""), [])
    }

    func testNothingElseChanges() {
        let text = """
        # gin x64-sikarugir10.0_6-r21 bottle=Games renderer=d3dmetal
        name is not a path, Users\\name is not after a backslash, myUsers\\name neither
        C:\\users\\Public\\Documents and C:\\users\\steamuser\\AppData and Z:\\Users\\Shared\\x
        C:/users/other/AppData and /Users/other/Library
        """
        XCTAssertEqual(redact(text), text)
        XCTAssertEqual(redact(text, home: "/", user: ""), text, "no name, nothing to hide")
    }

    func testTheDigestHidesThisMacsAccountName() throws {
        let home = NSHomeDirectory()
        try XCTSkipUnless(home.hasPrefix("/Users/"), "the Windows form is only seen under /Users")
        let name = (home as NSString).lastPathComponent
        let windows = "Z:" + home.replacingOccurrences(of: "/", with: "\\")
        let log = """
        # gin e bottle=b renderer=d3dmetal
        # HB_D3D12_REAL=\(windows)\\Library\\Application Support\\Highball\\engines\\e\\apd12.dll
        0124:err:module:import_dll Library L"\(windows.replacingOccurrences(of: "\\", with: "\\\\"))\\\\x.dll" not found
        0124:err:ntdll:open C:\\users\\\(NSUserName())\\AppData\\Roaming failed
        """
        let digest = BugReport.digest(log)
        XCTAssertFalse(digest.contains("\\" + name + "\\"), digest)
        XCTAssertFalse(digest.contains("\\" + NSUserName() + "\\"), digest)
        XCTAssertTrue(digest.contains(#"# HB_D3D12_REAL=Z:\Users\~\Library\Application Support"#), digest)
        XCTAssertTrue(digest.contains(#"L"Z:\\Users\\~\\x.dll""#), digest)
        XCTAssertTrue(digest.contains(#"C:\users\~\AppData\Roaming"#), digest)
    }

    // A line clipped at 300 characters could end inside the name, so the digest redacts first.
    func testTheDigestRedactsBeforeClipping() throws {
        let home = NSHomeDirectory()
        try XCTSkipUnless(home.hasPrefix("/Users/"), "the Windows form is only seen under /Users")
        let name = (home as NSString).lastPathComponent
        // "err: " and " C:\users\" put the name at 15 + padding, so a clip first would keep two of its letters.
        let padding = String(repeating: "x", count: BugReport.maxLineCharacters - 17)
        let digest = BugReport.digest("# wine x\nerr: \(padding) C:\\users\\\(name)\\AppData")
        XCTAssertFalse(digest.contains("users\\" + name.prefix(2)), digest)
        XCTAssertTrue(digest.contains("users\\~"), digest)
    }

    func testTheSessionReportsSettingsHideTheName() {
        var s = BottleSettings(name: "Gaming", engineID: "e")
        s.environment = ["GAME_SAVE_DIR": "\(NSHomeDirectory())/Saves"]
        let pin = Pin(name: "Game", path: "x.exe", arguments: ["-config", "C:\\users\\\(NSUserName())\\AppData\\x.ini"], environment: [:], renderer: nil)
        let summary = PlayReport.settingsSummary(s, pin: pin)
        XCTAssertTrue(summary.contains("GAME_SAVE_DIR=~/Saves"), summary)
        XCTAssertTrue(summary.contains(#"program arguments -config C:\users\~\AppData\x.ini"#), summary)
    }
}
