import CoreGraphics
import Testing
@testable import SkydiveGemma

@Test func highlightedRowNeedsOneTintedBandAcrossRepeatedColumns() throws {
    // Vision boxes are bottom-up, even when the display or image is flipped.
    let cells: [CGRect] = (0..<5).flatMap { row -> [CGRect] in
        [CGFloat(0.25), 0.57, 0.81].map { x in
            CGRect(x: x, y: 0.73 - CGFloat(row) * 0.105, width: 0.115, height: 0.06)
        }
    }
    for (w, h) in [(640, 420), (1200, 720)] {
        for dark in [false, true] {
            for selected in [[], [0], [1], [4], [1, 2], [0, 2, 4]] {
                let context = try #require(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.scaleBy(x: CGFloat(w), y: CGFloat(h))
                context.setFillColor(gray: dark ? 0.15 : 0.91, alpha: 1)
                context.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
                context.setFillColor(red: 0.1, green: 0.4, blue: 0.9, alpha: dark ? 0.8 : 0.2)
                // Sidebar and isolated colored badge are not a table selection.
                let side = CGRect(x: 0.01, y: 0.841, width: 0.12, height: 0.06)
                context.fill(side)
                for row in selected {
                    context.fill(CGRect(x: 0.2, y: cells[row * 3].minY - 0.01, width: 0.77, height: 0.08))
                }
                let image = try #require(context.makeImage())
                let expected = selected.count == 1 ? selected[0] * 3 : nil
                #expect(HighlightedRow.index(in: image, boxes: cells + [side]) == expected)
                #expect(HighlightedRow.index(in: image, boxes: Array(cells.prefix(3))) == nil)
            }
        }
    }
}
