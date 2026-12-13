import XCTest
@testable import HighballKit

final class SessionMarkersTests: XCTestCase {
    func testExecutableMarkerIsTheFileName() {
        let m = SessionWatch.markers(executable: URL(fileURLWithPath: "/b/drive_c/Games/Warframe/Tools/Launcher.exe"))
        XCTAssertEqual(m, ["Launcher.exe"])
        let ps = #"  123 ?? 0:01.00 C:\Games\Warframe\Tools\Launcher.exe -cluster:public"#
        XCTAssertTrue(SessionWatch.isAlive(markers: m, ps: ps))
        XCTAssertFalse(SessionWatch.isAlive(markers: m, ps: "  9 ?? 0:00.10 C:\\windows\\system32\\services.exe"))
    }

    /// highball#879: a Steam folder named in Chinese never matched, because ps without a UTF-8
    /// locale prints those bytes as escapes. The test process is put in the C locale, as an app
    /// started from Finder is, and the process list must still carry the name as it is.
    func testTheProcessListKeepsNamesOutsideASCII() throws {
        let name = "steamapps\\common\\Sense 不祥的预感 Démo\\"
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sh")
        child.arguments = ["-c", "sleep 5; true", name]   // a lone command would be exec'd, dropping the name
        try child.run()
        defer { child.terminate() }
        let saved = ProcessInfo.processInfo.environment["LC_ALL"]
        setenv("LC_ALL", "C", 1)
        defer { if let saved { setenv("LC_ALL", saved, 1) } else { unsetenv("LC_ALL") } }
        XCTAssertTrue(SessionWatch.currentProcessList().contains(name))
        XCTAssertTrue(SessionWatch.isAlive(markers: [name], ps: SessionWatch.currentProcessList()))
    }
}
