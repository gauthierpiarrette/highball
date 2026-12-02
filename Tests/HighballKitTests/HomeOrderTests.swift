import XCTest
@testable import HighballKit

/// The Home shelf and sidebar put installed games with play history first, then the rest by title.
final class HomeOrderTests: XCTestCase {
    private func item(_ title: String, installed: Bool, played: Date? = nil) -> HighballKit.LibraryItem {
        HighballKit.LibraryItem(source: .steam, id: "steam:\(title.hashValue)", title: title, bottleName: installed ? "Games" : nil,
                    installed: installed, installedOnMac: false, steamAppID: abs(title.hashValue % 100000), epicAppName: nil,
                    pinID: nil, artworkTall: nil, lastPlayed: played)
    }

    func testRecentlyPlayedComeFirstThenTheRestByTitle() {
        let now = Date()
        let items = [
            item("Zed", installed: true),
            item("Alpha", installed: true),
            item("Mid", installed: true, played: now.addingTimeInterval(-3600)),
            item("Newest", installed: true, played: now),
            item("Owned only", installed: false, played: now),
        ]
        XCTAssertEqual(LibraryIndex.installedForHome(items).map(\.title), ["Newest", "Mid", "Alpha", "Zed"])
    }

    func testNothingInstalledMeansAnEmptyRow() {
        XCTAssertTrue(LibraryIndex.installedForHome([item("Owned only", installed: false)]).isEmpty)
    }

    func testPlayingAnInstalledGameMovesItAheadOfOlderPlaysAndUnplayedGames() {
        let earlier = Date(timeIntervalSince1970: 1)
        let later = Date(timeIntervalSince1970: 2)
        let older = item("Portal", installed: true, played: earlier)
        let unplayed = item("Quake", installed: true)
        let mac = HighballKit.LibraryItem(source: .gog, id: "gog:1", title: "Zed", bottleName: nil,
                                          installed: false, installedOnMac: true)
        let title: (HighballKit.LibraryItem) -> String = { $0.id == mac.id ? "Alpha" : $0.title }
        XCTAssertEqual(LibraryIndex.installedForHome([unplayed, older, mac, item("Hades", installed: true)], title: title).map(\.title),
                       ["Portal", "Zed", "Hades", "Quake"])
        XCTAssertEqual(LibraryIndex.installedForHome([unplayed, older, mac, item("Hades", installed: true, played: later)],
                                                     title: title).map(\.title),
                       ["Hades", "Portal", "Zed", "Quake"])
    }
}
