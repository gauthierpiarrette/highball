import XCTest
@testable import HighballKit

/// `KERN_PROCARGS2` read in order (ProcessTable.commandLineAndEnvironment). Wine's loader moves the
/// program's command line left over its own path and zero fills the rest, so the kernel's argc
/// counts one string more than the program has and a run of NULs sits before the environment.
final class ProcessTableCommandLineTests: XCTestCase {
    /// argc as the kernel writes it, then each piece as raw bytes.
    private func procargs(argc: Int32, _ pieces: [[UInt8]]) -> [UInt8] {
        withUnsafeBytes(of: argc.littleEndian) { Array($0) } + pieces.flatMap { $0 }
    }
    private func z(_ text: String) -> [UInt8] { Array(text.utf8) + [0] }
    private func nuls(_ count: Int) -> [UInt8] { [UInt8](repeating: 0, count: count) }

    private let loader = "/Users/x/Library/Application Support/Highball/engines/x64-sikarugir10.0_6-r30/bin/wine"

    /// The layout measured on Wine 10 r30 and Wine 11 r35: argc 2, the executable path and its
    /// padding, the one argument, some 125 NULs where the loader's path was, then the environment,
    /// here with WINEPREFIX first as a Swift dictionary can order it.
    func testWinesLayoutKeepsTheFirstEnvironmentEntry() throws {
        let bytes = procargs(argc: 2, [z(loader), nuls(3), z("ProbeGame.exe"), nuls(125),
                                       z("WINEPREFIX=/Users/x/Library/Application Support/Highball/bottles/Games"),
                                       z("COMMAND_MODE=unix2003"), z("WINEMSYNC=1"), z("HOME=/Users/x"),
                                       nuls(2), z("executable_path=\(loader)")])
        let parsed = try XCTUnwrap(ProcessTable.commandLineAndEnvironment(procargs: bytes))
        XCTAssertEqual(parsed.executablePath, loader)
        XCTAssertEqual(parsed.arguments, ["ProbeGame.exe"])
        XCTAssertEqual(parsed.environment["WINEPREFIX"], "/Users/x/Library/Application Support/Highball/bottles/Games")
        XCTAssertEqual(parsed.environment["COMMAND_MODE"], "unix2003")
        XCTAssertEqual(parsed.environment["WINEMSYNC"], "1")
        XCTAssertEqual(parsed.environment["HOME"], "/Users/x")
    }

    /// A Windows command line of several words keeps them all, with the hole after the last.
    func testWinesLayoutWithSeveralArguments() throws {
        let bytes = procargs(argc: 4, [z(loader), nuls(5), z(#"C:\Games\Foo\Foo.exe"#), z("-windowed"), z("-dx11"), nuls(90),
                                       z("PATH=/usr/bin")])
        let parsed = try XCTUnwrap(ProcessTable.commandLineAndEnvironment(procargs: bytes))
        XCTAssertEqual(parsed.arguments, [#"C:\Games\Foo\Foo.exe"#, "-windowed", "-dx11"])
        XCTAssertEqual(parsed.environment, ["PATH": "/usr/bin"])
    }

    func testAnOrdinaryLayoutIsAsBefore() throws {
        let bytes = procargs(argc: 3, [z("/bin/sleep"), nuls(6), z("sleep"), z("-x"), z("10"),
                                       z("PATH=/usr/bin:/bin"), z("LANG=C"), z("NOEQUALS"), z("EMPTY=")])
        let parsed = try XCTUnwrap(ProcessTable.commandLineAndEnvironment(procargs: bytes))
        XCTAssertEqual(parsed.executablePath, "/bin/sleep")
        XCTAssertEqual(parsed.arguments, ["sleep", "-x", "10"])
        XCTAssertEqual(parsed.environment, ["PATH": "/usr/bin:/bin", "LANG": "C", "EMPTY": ""], "an entry without = is left out")
    }

    func testAnEmptyArgumentInTheMiddleIsKept() throws {
        let bytes = procargs(argc: 3, [z("/usr/bin/prog"), nuls(2), z("prog"), z(""), z("x"), z("A=1")])
        let parsed = try XCTUnwrap(ProcessTable.commandLineAndEnvironment(procargs: bytes))
        XCTAssertEqual(parsed.arguments, ["prog", "", "x"])
        XCTAssertEqual(parsed.environment, ["A": "1"])
    }

    func testNoEnvironmentAndNoArguments() throws {
        XCTAssertEqual(try XCTUnwrap(ProcessTable.commandLineAndEnvironment(procargs: procargs(argc: 1, [z("/p"), z("p")]))).arguments, ["p"])
        let none = try XCTUnwrap(ProcessTable.commandLineAndEnvironment(procargs: procargs(argc: 0, [z("/p"), z("A=1")])))
        XCTAssertEqual(none.arguments, [])
        XCTAssertEqual(none.environment, ["A": "1"])
    }

    /// A buffer the kernel cut short, or bytes that are no such layout, give nil or what they hold,
    /// and never read past their end.
    func testTruncatedAndGarbageBuffers() {
        XCTAssertNil(ProcessTable.commandLineAndEnvironment(procargs: []))
        XCTAssertNil(ProcessTable.commandLineAndEnvironment(procargs: [2, 0, 0]))
        XCTAssertNil(ProcessTable.commandLineAndEnvironment(procargs: procargs(argc: 2, [])), "no executable path")
        XCTAssertNil(ProcessTable.commandLineAndEnvironment(procargs: procargs(argc: 3, [z("/p"), z("a"), z("b")])), "an argument missing")
        XCTAssertNil(ProcessTable.commandLineAndEnvironment(procargs: procargs(argc: -1, [z("/p"), z("a")])))
        XCTAssertNil(ProcessTable.commandLineAndEnvironment(procargs: procargs(argc: .max, [z("/p"), z("a"), nuls(40)])))
        XCTAssertNil(ProcessTable.commandLineAndEnvironment(procargs: procargs(argc: 1, [Array("/no/terminator".utf8)])))
        let cut = ProcessTable.commandLineAndEnvironment(procargs: procargs(argc: 1, [z("/p"), z("p"), Array("A=1".utf8)]))
        XCTAssertEqual(cut?.arguments, ["p"])
        XCTAssertEqual(cut?.environment, ["A": "1"], "a last entry the buffer cut keeps what it holds")
        var generator = SystemRandomNumberGenerator()
        for length in 0..<512 {
            let bytes = (0..<length).map { _ in UInt8.random(in: 0...3, using: &generator) == 0 ? 0 : UInt8.random(in: 0...255, using: &generator) }
            if let parsed = ProcessTable.commandLineAndEnvironment(procargs: bytes) {
                XCTAssertLessThanOrEqual(parsed.arguments.count, length)
            }
        }
    }

    /// The paths a Wine loader runs under. The Wine 11 engine r35's were measured, for the first
    /// process and its children alike, Wine 10's comes from its source, an arm64 engine's is a link
    /// to the signed helper (WineLoaderHelper). The server, the x87 sidecar and Mac programs are none.
    func testWineLoaderPaths() {
        let engines = "/Users/x/Library/Application Support/Highball/engines"
        let helper = WineLoaderHelper.binary(inAppBundle: URL(fileURLWithPath: "/Applications/Highball.app")).path
        for path in ["\(engines)/x64-crossover26.3-r35/engine/lib/wine/x86_64-unix/wine",
                     "\(engines)/x64-crossover26.3-r35/engine/bin/wine",
                     "\(engines)/x64-sikarugir10.0_6-r30/engine/lib/wine/../../bin/wine",
                     "\(engines)/arm64-wine11.18-r1/engine/lib/wine/aarch64-unix/wine", helper,
                     "/usr/local/bin/wine64", "/opt/wine/bin/wine-preloader", "/opt/wine/bin/wine64-preloader",
                     // CrossOver's link to its loader under the program's name, with WINEDLLPATH set.
                     "/var/folders/ab/cd/T/winetemp-16777229-123456-501-20/Spider-Man2.exe"] {
            XCTAssertTrue(ProcessTable.isWineLoader(executablePath: path), path)
        }
        for path in ["\(engines)/x64-crossover26.3-r35/engine/lib/wine/../../bin/wineserver",
                     "\(engines)/x64-crossover26.3-r35/x87sidecar/x87sidecar", "/bin/zsh", "/usr/local/bin/mono",
                     "/Users/x/.build/debug/highball", "C:\\Games\\Wine\\Game.exe", "",
                     "/var/folders/ab/cd/T/winetemp-notes.txt", "/Users/x/winetemplates/Game"] {
            XCTAssertFalse(ProcessTable.isWineLoader(executablePath: path), path)
        }
    }

    /// The real thing for an ordinary process: this test's own command line, and the path it was
    /// started by, which is the file proc_pidpath names once both are resolved.
    func testOurOwnProcessReadsBack() throws {
        let parsed = try XCTUnwrap(ProcessTable.commandLineAndEnvironment(of: getpid()))
        XCTAssertEqual(parsed.arguments, CommandLine.arguments)
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        XCTAssertGreaterThan(proc_pidpath(getpid(), &buffer, UInt32(buffer.count)), 0)
        XCTAssertEqual(URL(fileURLWithPath: parsed.executablePath).resolvingSymlinksInPath().path,
                       URL(fileURLWithPath: String(cString: buffer)).resolvingSymlinksInPath().path)
        if !parsed.environment.isEmpty {   // empty when the kernel hides it, as for Apple's own programs
            XCTAssertEqual(parsed.environment["PATH"], ProcessInfo.processInfo.environment["PATH"])
        }
    }
}
