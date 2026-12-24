import CoreGraphics
import Foundation

/// Look for a single tinted row spanning multiple text columns. A colored
/// sidebar selection, alternating stripes or an isolated badge aren't enough.
/// Rects use Vision's normalized bottom-left coordinate system.
package enum HighlightedRow {
    private typealias RGB = SIMD3<Int>

    package static func index(in image: CGImage, boxes: [CGRect]) -> Int? {
        let w = image.width, h = image.height
        guard (6...300).contains(boxes.count), max(w, h) <= 2048,
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let bytes = ctx.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        defer { withExtendedLifetime(ctx) {} }

        // The dominant color inside an OCR box is normally its background,
        // not the text. Sample a fixed grid, independent of display scale.
        func tint(_ rect: CGRect) -> RGB? {
            var counts = [RGB: Int]()
            for j in 0..<7 {
                let y = Int((1 - rect.minY - (CGFloat(j) + 0.5) * rect.height / 7) * CGFloat(h))
                guard (0..<h).contains(y) else { return nil }
                for i in 0..<11 {
                    let x = Int((rect.minX + (CGFloat(i) + 0.5) * rect.width / 11) * CGFloat(w))
                    guard (0..<w).contains(x) else { return nil }
                    let n = (y * w + x) * 4
                    counts[RGB(Int(bytes[n]), Int(bytes[n + 1]), Int(bytes[n + 2])), default: 0] += 1
                }
            }
            guard let (rgb, count) = counts.max(by: { $0.value < $1.value }),
                  count >= 30, rgb.max() - rgb.min() >= 15 else { return nil }
            return rgb
        }

        let colors = boxes.map(tint)
        var match: Int?
        for i in boxes.indices {
            guard let color = colors[i] else { continue }
            let cell = boxes[i]
            let row = boxes.indices.filter { k in
                guard abs(cell.midY - boxes[k].midY) < cell.height * 0.5, let other = colors[k] else { return false }
                let difference = color &- other
                return difference.min() >= -8 && difference.max() <= 8
            }
            guard row.min(by: { boxes[$0].minX < boxes[$1].minX }) == i,
                  let last = row.max(by: { boxes[$0].minX < boxes[$1].minX }),
                  boxes[last].minX - cell.minX >= 0.25 else { continue }
            // Require other entries aligned to both edges of this table.
            for column in [cell, boxes[last]] {
                let peers = boxes.filter { abs($0.minX - column.minX) < 0.04 && abs($0.midY - cell.midY) > cell.height }
                guard peers.count >= 2 else { return nil }
            }
            guard match == nil else { return nil }
            match = i
        }
        return match
    }
}
