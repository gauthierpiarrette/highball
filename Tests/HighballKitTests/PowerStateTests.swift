import XCTest
@testable import HighballKit

/// highball#978: a game that "sometimes lags when unplugged", and a launch log that could not say
/// whether the Mac was on battery or in Low Power Mode.
final class PowerStateTests: XCTestCase {
    func testEachCaseHasItsLine() {
        XCTAssertEqual(PowerState(source: .ac, lowPowerMode: false).headerLine, "# power AC\n")
        XCTAssertEqual(PowerState(source: .ac, lowPowerMode: true).headerLine, "# power AC, Low Power Mode on\n")
        XCTAssertEqual(PowerState(source: .battery, lowPowerMode: false).headerLine, "# power battery\n")
        XCTAssertEqual(PowerState(source: .battery, lowPowerMode: true).headerLine, "# power battery, Low Power Mode on\n")
        XCTAssertEqual(PowerState(source: .ups, lowPowerMode: false).headerLine, "# power UPS\n")
        XCTAssertEqual(PowerState(source: nil, lowPowerMode: false).headerLine, "# power unknown\n")
        XCTAssertEqual(PowerState(source: nil, lowPowerMode: true).headerLine, "# power unknown, Low Power Mode on\n")
    }

    func testIOKitsTypesMapToSources() {
        XCTAssertEqual(PowerState.source(providingType: "AC Power"), .ac)
        XCTAssertEqual(PowerState.source(providingType: "Battery Power"), .battery)
        XCTAssertEqual(PowerState.source(providingType: "UPS Power"), .ups)
        XCTAssertNil(PowerState.source(providingType: "Solar Power"))
    }

    func testThisMacGivesALine() {
        let line = PowerState.current().headerLine
        XCTAssertTrue(line.hasPrefix("# power "), line)
        XCTAssertTrue(line.hasSuffix("\n"), line)
    }

    private func header(power: PowerState) -> String {
        let root = FileManager.default.temporaryDirectory.appending(path: "hb-power-\(UUID().uuidString)")
        let manifest = EngineManifest(id: "power-test", displayName: "Power test", arch: "x86_64", minMacOS: "14.0", components: [:])
        let engine = InstalledEngine(manifest: manifest, root: root.appending(path: "engine"))
        let bottle = Bottle(url: root.appending(path: "bottle"), settings: BottleSettings(name: "Games", engineID: manifest.id))
        return WineRunner.launchHeader(engine: engine, bottle: bottle, renderer: .dxvk, env: [:], args: ["steam.exe"], power: power)
    }

    func testTheLaunchHeaderCarriesTheGivenState() {
        let lines = header(power: PowerState(source: .battery, lowPowerMode: true)).split(separator: "\n").map(String.init)
        XCTAssertTrue(lines.contains("# power battery, Low Power Mode on"), lines.joined(separator: "\n"))
        XCTAssertEqual(lines.first, "# gin power-test bottle=Games renderer=dxvk")
        XCTAssertEqual(lines.dropFirst().first, "# wine steam.exe")
        XCTAssertTrue(lines.dropFirst(2).first?.hasPrefix("# sync=") ?? false, "the sync line keeps its place")
        XCTAssertTrue(header(power: PowerState(source: .ac, lowPowerMode: false)).contains("\n# power AC\n"))
    }

    // Readers of the log treat every "#" line as the header: the digest keeps it, and a log of
    // header and exit line only still counts as one with no output.
    func testTheNewLineIsReadAsHeader() throws {
        let text = header(power: PowerState(source: .battery, lowPowerMode: false)) + "# exit=0 after 0s\n"
        XCTAssertTrue(BugReport.digest(text).contains("# power battery"))
        let log = FileManager.default.temporaryDirectory.appending(path: "hb-power-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: log) }
        try text.write(to: log, atomically: true, encoding: .utf8)
        XCTAssertFalse(LaunchLogs.hasOutput(log))
    }
}
