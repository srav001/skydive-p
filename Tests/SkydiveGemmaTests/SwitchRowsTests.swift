import Foundation
import ImageIO
import Testing
@testable import SkydiveGemma

@Test func readAlignedThumbsInBothAppearancesButNeverGuessFromSliders() throws {
    let boxes = (0..<4).map { row in
        CGRect(x: 38.0 / 480, y: 1 - CGFloat(69 + 48 * row) / 286, width: 130.0 / 480, height: 16.0 / 286)
    }
    func load(_ name: String) throws -> CGImage {
        let file = URL(filePath: "Tests/SkydiveCoreTests/Fixtures/\(name).png")
        let source = try #require(CGImageSourceCreateWithURL(file as CFURL, nil))
        return try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }
    let light = try load("switches-light")
    #expect(SwitchRows.read(light, boxes: boxes) == [0: false, 1: true, 2: false, 3: false])
    #expect(try SwitchRows.read(load("switches-dark"), boxes: boxes) == [0: false, 1: true, 2: true, 3: true])
    #expect(try SwitchRows.read(load("sliders"), boxes: boxes).isEmpty)
    #expect(SwitchRows.read(light, boxes: [boxes[0], boxes[0]]).isEmpty)
    #expect(SwitchRows.read(light, boxes: [boxes[0], .zero, .infinite]).isEmpty)
}
