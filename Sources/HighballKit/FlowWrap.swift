import CoreGraphics

/// Row-wrapping geometry for horizontal chip and tag lists.
public enum FlowWrap {
    public struct Arrangement: Equatable, Sendable {
        public let size: CGSize
        public let origins: [CGPoint]

        public init(size: CGSize, origins: [CGPoint]) {
            self.size = size
            self.origins = origins
        }
    }

    /// Computes the bounding size and top-left origin for each item, wrapping onto a new row
    /// whenever adding an item would exceed `maxWidth` (when finite). Items within each row are
    /// vertically centred against the tallest item in that row.
    public static func arrange(
        sizes: [CGSize],
        maxWidth: CGFloat?,
        horizontalSpacing: CGFloat = 6,
        verticalSpacing: CGFloat = 6
    ) -> Arrangement {
        guard !sizes.isEmpty else { return Arrangement(size: .zero, origins: []) }
        let limit = maxWidth.flatMap { $0.isFinite ? max(0, $0) : nil }

        var origins = Array(repeating: CGPoint.zero, count: sizes.count)
        var rowStart = 0
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var usedWidth: CGFloat = 0

        func finishRow(upTo end: Int) {
            guard end > rowStart else { return }
            for i in rowStart..<end {
                origins[i].y = y + (rowHeight - sizes[i].height) / 2
            }
            usedWidth = max(usedWidth, max(0, x - horizontalSpacing))
        }

        for (i, size) in sizes.enumerated() {
            if let limit, x > 0, x + size.width > limit {
                finishRow(upTo: i)
                x = 0
                y += rowHeight + verticalSpacing
                rowHeight = 0
                rowStart = i
            }
            origins[i] = CGPoint(x: x, y: y)
            x += size.width + horizontalSpacing
            rowHeight = max(rowHeight, size.height)
        }
        finishRow(upTo: sizes.count)

        return Arrangement(size: CGSize(width: usedWidth, height: y + rowHeight), origins: origins)
    }
}
