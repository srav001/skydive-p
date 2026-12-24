import CoreGraphics
import Foundation

/// Relate the knob to the surrounding track rather than guessing from the
/// accent color. Only groups of aligned switches, never an isolated blob.
package enum SwitchRows {
    private struct Mark {
        let index: Int
        let x, y, height: Int
        let on: Bool
    }

    package static func read(_ image: CGImage, boxes: [CGRect]) -> [Int: Bool] {
        let w = image.width, h = image.height
        guard (2...300).contains(boxes.count), min(w, h) >= 20, max(w, h) <= 2048,
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else { return [:] }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let bytes = ctx.data?.assumingMemoryBound(to: UInt8.self) else { return [:] }
        defer { withExtendedLifetime(ctx) {} }
        func sample(_ x: Int, _ y: Int) -> Int { Int(bytes[y * w + x]) }

        func locate(_ index: Int) -> Mark? {
            let rect = boxes[index]
            guard CGRect(x: 0, y: 0, width: 1, height: 1).contains(rect) else { return nil }
            let y = Int((1 - rect.midY) * CGFloat(h)), font = Int(rect.height * CGFloat(h))
            guard (1..<(h - 1)).contains(y), font >= 6 else { return nil }
            var x = max(1, Int(rect.maxX * CGFloat(w)) + font / 2)
            var mark: Mark?
            while x < w - 1 {
                if sample(x, y) < 246 { x += 1; continue }
                let left = x
                while x < w && sample(x, y) >= 246 { x += 1 }
                let width = x - left, center = (x + left) / 2
                guard width >= font, width <= 4 * font else { continue }
                var top = y, end = y
                while top > 0 && sample(center, top - 1) >= 246 { top -= 1 }
                while end < h && sample(center, end) >= 246 { end += 1 }
                let height = end - top, mid = (top + end) / 2
                guard height >= 8, width * 10 >= 12 * height, width < 2 * height,
                      mid >= height, mid + height < h, left > height, x + height < w else { continue }
                // The track extends beyond exactly one end of the white
                // thumb. Check it against the local background on both sides.
                let before = sample(left - height / 2, mid), after = sample(x + height / 2, mid)
                let outside = sample(center, mid - 4 * height / 5)
                guard abs(outside - sample(center, mid + 4 * height / 5)) < 10,
                      min(abs(before - outside), abs(after - outside)) < 9,
                      max(abs(before - outside), abs(after - outside)) > 15,
                      sample(center, top - 1) < 244, sample(center, end) < 244 else { continue }
                let on = abs(before - outside) > abs(after - outside)
                guard mark == nil else { return nil }
                mark = Mark(index: index, x: center + (on ? -1 : 1) * height * 9 / 20, y: mid, height: height, on: on)
            }
            return mark
        }

        // Only the label closest to the track can own it.
        let found = boxes.indices.compactMap(locate).sorted { boxes[$0.index].maxX > boxes[$1.index].maxX }
        var rows = [Mark]()
        for mark in found {
            if rows.contains(where: { $0.x == mark.x && $0.y == mark.y }) { continue }
            if let first = rows.first {
                guard abs(first.x - mark.x) <= mark.height / 4, abs(first.height - mark.height) <= mark.height / 5,
                      abs(boxes[first.index].minX - boxes[mark.index].minX) * CGFloat(w) < CGFloat(mark.height),
                      rows.allSatisfy({ abs($0.y - mark.y) > mark.height }) else { return [:] }
            }
            rows.append(mark)
        }
        guard rows.count >= 2 else { return [:] }
        return Dictionary(uniqueKeysWithValues: rows.map { ($0.index, $0.on) })
    }
}
