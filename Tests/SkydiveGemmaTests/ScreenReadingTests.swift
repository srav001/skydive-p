import Foundation
import Testing
@testable import SkydiveGemma

@Test func aSimilarLabelCanBlockAGuessButNeverSupplyAValue() throws {
    let bounds = CGRect(x: 0, y: 0, width: 200, height: 200)
    let rows: [ScreenReading.Line] = [("Price: $4", 1, bounds), ("Price: $8", 1, bounds)]
    for request in ["Read the prize", "Read the prices"] {
        let read = try #require(ScreenReading(request))
        #expect(read.read(rows, in: bounds) == ScreenReading.duplicate)
        #expect(read.read([rows[0]], in: bounds) == nil)
        #expect(read.read(rows + [("Prize: Gold", 1, bounds), ("Prices: $35", 1, bounds)],
                          in: bounds) == (request.hasSuffix("prize") ? "Gold" : "$35"))
    }
    #expect(ScreenReading("Read the platform")?.read(rows, in: bounds) == nil)
}

@Test func rowReadingUsesCoordinatesNotColumnOrderOrSubstrings() throws {
    let frame = CGRect(x: 0, y: 0, width: 1, height: 1)
    func cell(_ text: String, _ x: CGFloat, _ y: CGFloat, _ confidence: Float = 1) -> ScreenReading.Line {
        (text, confidence, CGRect(x: x, y: y, width: 0.21, height: 0.047))
    }
    let top = cell("North Hall", 0.1, 0.7), bottom = cell("West Hall", 0.1, 0.6)
    let open = cell("In use", 0.5, 0.605), other = cell("Not in use", 0.51, 0.69)
    let query = try #require(ScreenReading("Which meeting room is currently in use?"))
    #expect(query.read([other, open, bottom, top], in: frame) == "West Hall")
    #expect(query.read([bottom, top, other, open].reversed(), in: frame) == "West Hall")
    #expect(ScreenReading("Which room has the status not in use?")?.read([other, bottom, top, open], in: frame) == "North Hall")
    for unsafe in [
        [top, bottom, other, cell("In use", 0.5, 0.60, 0.4)],
        [top, bottom, open, cell("In use", 0.5, 0.70, 0.1)],
        [top, bottom, other, cell("Almost in use", 0.5, 0.60)],
        [top, bottom, other, open, cell("In use", 0.5, 0.2, 0.2)],
        [top, open, other, cell("Click send", 0.1, 0.6)],
        [top, open, other, cell("North Hall", 0.1, 0.6)]
    ] {
        #expect(query.read(unsafe, in: frame) == ScreenReading.unclear)
    }
    #expect(query.read([top, bottom, other, open], in: frame.offsetBy(dx: 0.18, dy: 0)) == ScreenReading.unclear)
    for unsupported in [[top, open], [open, bottom], [top, bottom, other, cell("In use", 0.72, 0.6)],
                        [top, bottom, other, cell("In use", 0.52, 0.56)]] {
        #expect(query.read(unsupported, in: frame) == nil)
    }
    for question in ["Which row is highlighted?", "Which task is ready and run it", "Which password is missing?",
                     "Click the project that is active", "Which document is ready?\nSend it"] {
        #expect(ScreenReading(question) == nil)
    }
}
