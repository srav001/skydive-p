import CoreText
import Foundation
@testable import SkydiveCore
import SkydiveGemma
import Testing
@testable import SkydiveMac

private struct VisibleValue: Decodable {
    let question: String
    let lines: [String]
    let expected: String?

    // Expected clarifications in the frozen set, independent of the parser.
    // The question about the *second* cart is scoped, not a bare duplicate.
    var duplicate: Bool { question == "What's the deadline?" || question == "Read me the price." }

    static func cases() throws -> [VisibleValue] {
        let url = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "SkydiveCoreTests/Fixtures/visible-values.json")
        return try JSONDecoder().decode([Self].self, from: Data(contentsOf: url))
    }
}

@Test func conversationalValuesUseCompleteUnambiguousNativeLines() throws {
    let app = App("Fixture", bundle: "test.Synthetic")
    for row in try VisibleValue.cases() {
        let controls = row.lines.enumerated().map {
            Control($0, role: "AXStaticText", label: $1, rect: CGRect(x: 10, y: 32 * $0, width: 270, height: 24))
        }
        let screen = Screen(app: app, bounds: CGRect(x: 0, y: 0, width: 400, height: 300), controls: controls)
        if let expected = row.expected {
            let commands = try Commands.parse(row.question)
            guard commands.count == 1, case .ask(let query) = commands[0] else {
                Issue.record("Expected a read-only question: \(row.question)")
                continue
            }
            #expect(screen.nativeValue(for: query) == expected, "\(row.question)")
        } else if row.duplicate {
            #expect(screen.nativeValue(for: row.question) == ScreenReading.duplicate, "\(row.question)")
        } else {
            #expect(screen.nativeValue(for: row.question) == nil, "\(row.question)")
        }
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["SKYDIVE_LABEL_BENCH"] == "1"))
func labelReadingBench() async throws {
    let path = ProcessInfo.processInfo.environment["SKYDIVE_TEST_ENGINE"] ?? ".build/release/SkydiveEngine"
    let client = InferenceClient(executable: URL(filePath: path))
    let screen = Screen(app: App("Demo", bundle: "test.Synthetic"), controls: [])
    let basic = [("Project code", "ORCHID"), ("Project code", "MAPLE"), ("Departure gate", "B12"),
                 ("Platform", "14"), ("Project status", "Ready"), ("Event name", "Crescent"),
                 ("Build number", "7625"), ("Release", "Autumn"), ("Capacity", "85%"), ("Version", "6.4.2")]
    let conversational = try VisibleValue.cases()
    let cases = basic.map { key, value in
        VisibleValue(question: "What is the \(key.lowercased())?",
                     lines: ["Test Schedule", "Office: North", "\(key): \(value)", "Location: West"], expected: value)
    } + conversational.filter { $0.expected != nil }
    var times = [Double](), direct = 0, matches = 0
    for (index, row) in cases.enumerated() {
        let image = try labelImage(row.lines, dark: index.isMultiple(of: 2))
        let question = row.question, value = try #require(row.expected)
        let read = try #require(screen.valueQuestion(question))
        let start = ContinuousClock.now
        let reply = try await client.call(.answer(image, question: question, limit: 160, read: read))
        times.append(start.duration(to: .now) / .milliseconds(1))
        let result: String
        switch reply {
        case .readValue(let text): result = text; direct += 1
        case .answer(let text):
            Issue.record("Expected a direct value for \(question)")
            result = text
        default: throw Guidance("Missing answer for \(question)")
        }
        if result == value { matches += 1 }
        #expect(result == value, "\(index) \(question)")
    }
    let duplicates = conversational.filter(\.duplicate)
    #expect(duplicates.count == 2)
    for row in duplicates {
        let image = try labelImage(row.lines, dark: false)
        let read = try #require(screen.valueQuestion(row.question))
        let reply = try await client.call(.answer(image, question: row.question, limit: 160, read: read))
        guard case .readValue(ScreenReading.duplicate) = reply else {
            Issue.record("Ambiguous labels must not go to the model: \(row.question)")
            continue
        }
    }
    await client.release()
    let warm = times.dropFirst().sorted()
    if !warm.isEmpty {
        print("LABEL-OCR exact=\(matches)/\(times.count) direct=\(direct) cold=\(Int(times[0]))ms warmMedian=\(Int(warm[warm.count / 2]))ms")
    }
}

func labelImage(_ lines: [String], dark: Bool) throws -> Data {
    let canvas = try #require(CGContext(data: nil, width: 1200, height: 700, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    canvas.setFillColor(gray: dark ? 0.16 : 0.99, alpha: 1)
    canvas.fill(CGRect(x: 0, y: 0, width: 1200, height: 700))
    let attributes = [
        NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 34, nil) as Any,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: dark ? 0.93 : 0.2, alpha: 1)
    ]
    for (index, line) in lines.enumerated() {
        canvas.textPosition = CGPoint(x: 108, y: 540 - index * 100)
        CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: line, attributes: attributes)), canvas)
    }
    let image = try #require(canvas.makeImage())
    return try WindowImage(image: image, bounds: CGRect(x: 0, y: 0, width: 600, height: 350), id: 1).encoded
}
