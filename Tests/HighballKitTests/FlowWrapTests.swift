import XCTest

@testable import HighballKit

final class FlowWrapTests: XCTestCase {
    func testEmptyInputProducesZeroSize() {
        let layout = FlowWrap.arrange(sizes: [], maxWidth: 300)
        XCTAssertEqual(layout.size, .zero)
        XCTAssertEqual(layout.origins, [])
    }

    func testUnboundedWidthKeepsSingleRowAndCentersShorterItems() {
        let sizes = [
            CGSize(width: 80, height: 22),
            CGSize(width: 90, height: 22),
            CGSize(width: 40, height: 16),
        ]
        let layout = FlowWrap.arrange(sizes: sizes, maxWidth: nil, horizontalSpacing: 6, verticalSpacing: 6)
        XCTAssertEqual(layout.size, CGSize(width: 222, height: 22))
        XCTAssertEqual(layout.origins, [
            CGPoint(x: 0, y: 0),
            CGPoint(x: 86, y: 0),
            CGPoint(x: 182, y: 3),
        ])
    }

    func testWrapsItemsOntoMultipleRowsWithoutExceedingMaxWidth() {
        let sizes = [
            CGSize(width: 120, height: 22),
            CGSize(width: 120, height: 22),
            CGSize(width: 120, height: 22),
            CGSize(width: 40, height: 18),
        ]
        let layout = FlowWrap.arrange(sizes: sizes, maxWidth: 260, horizontalSpacing: 6, verticalSpacing: 6)
        XCTAssertEqual(layout.size, CGSize(width: 246, height: 50))
        XCTAssertEqual(layout.origins, [
            CGPoint(x: 0, y: 0),
            CGPoint(x: 126, y: 0),
            CGPoint(x: 0, y: 28),
            CGPoint(x: 126, y: 30),
        ])
    }

    func testOversizedLeadingItemStaysOnRowAndFollowingItemWraps() {
        let sizes = [
            CGSize(width: 300, height: 22),
            CGSize(width: 80, height: 22),
        ]
        let layout = FlowWrap.arrange(sizes: sizes, maxWidth: 200, horizontalSpacing: 6, verticalSpacing: 6)
        XCTAssertEqual(layout.size, CGSize(width: 300, height: 50))
        XCTAssertEqual(layout.origins, [
            CGPoint(x: 0, y: 0),
            CGPoint(x: 0, y: 28),
        ])
    }
}
