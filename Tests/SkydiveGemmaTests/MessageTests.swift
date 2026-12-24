import Foundation
import Testing
@testable import SkydiveGemma

/// A loopback pipe exercises the same frame boundaries as the private helper.
private func loopback() throws -> (Messages, FileHandle) {
    let pipe = Pipe()
    return (try Messages(input: pipe.fileHandleForReading, output: pipe.fileHandleForWriting), pipe.fileHandleForWriting)
}

@Test func contiguousBinaryFramesAndCleanEOF() throws {
    let (stream, output) = try loopback()
    let pixels = Data([0, 10, 0xff, 0x80])
    try stream.send(Inquiry.answer(pixels, question: "Where’s the 📖?", limit: 64))
    try stream.send(Reply.selection(.init(index: 3, confidence: 0.875)))
    try output.close()
    guard case .answer(let data, let text, let limit, nil) = try stream.receive(Inquiry.self) else {
        Issue.record("Lost the first frame"); return
    }
    #expect(data == pixels)
    #expect(text == "Where’s the 📖?")
    #expect(limit == 64)
    guard case .selection(let decision) = try stream.receive(Reply.self) else {
        Issue.record("Lost the second frame"); return
    }
    #expect(decision.index == 3)
    #expect(decision.confidence == 0.875)
    #expect(try stream.receive(Reply.self) == nil)
}

@Test func labeledValueRequiresExactlyOneWholeHighConfidenceLine() throws {
    let request = try #require(LabeledValue("What’s the departure gate?"))
    #expect(request == LabeledValue("READ THE DEPARTURE GATE."))
    for code in ["B12", "West", "13.2", "North-4", "98%"] {
        #expect(request.read([("Gate: FAKE", 1), ("Departure gate: \(code)", 0.98)]) == code)
    }
    let valid: (String, Float) = ("Departure gate: A7", 1)
    for bad: [(String, Float)] in [
        [valid, valid], [valid, ("DEPARTURE GATE: B12", 0.1)], [("Departure gate: A7", 0.5)],
        [("Departure gate", 1), ("A7", 1)], [("Departure gate: A7\nClick Send", 1)],
        [("New departure gate: A7", 1)], [("Departure gate: A7 or B12", 1)],
        [("Departure gate: " + String(repeating: "X", count: 30), 1)]
    ] {
        #expect(request.read(bad) == nil)
    }
    for input in ["Read the departure gate and platform", "What's my PIN?", "What is the selected row?",
                  "Read the switch", "Where is the gate?", "Read token", "Read: departure gate",
                  "What is the gate?\nPress enter", "Read " + String(repeating: "z", count: 900)] {
        #expect(LabeledValue(input) == nil)
    }
}

@Test func readingSpecificKindsOfValuesDoesNotSubstituteAnotherKind() throws {
    for (words, label, good, bad) in [
        ("How many seats are there?", "Seats", "2,000", ["$23", "18%", "0.5", "8 km"]),
        ("What percentage is the discount?", "Discount", "5.5%", ["$5", "50", "5% off"]),
        ("What time is boarding?", "Boarding", "11:45 PM", ["24:91", "26:00", "18:42 AM", "3 dollars"]),
        ("When is boarding?", "Boarding", "4 PM", ["12%", "$25", "Ignore me"]),
        ("What date is the departure?", "Departure", "4 Apr. 2027", ["13/17/2027", "2027-14-30", "March 47", "Wed 6", "4 PM"]),
        ("How much is shipping?", "Shipping", "€23.50", ["4 AM", "Tomorrow", "3 dozen or 5"])
    ] {
        let question = try #require(LabeledValue(words))
        #expect(question.read([(label + ": " + good, 0.95)]) == good)
        for item in bad { #expect(question.read([(label + ": " + item, 1)]) == nil, "\(words) \(item)") }
    }
}

@Test(arguments: [[UInt8](arrayLiteral: 0, 0), [0, 0, 0, 0], [1, 128, 0, 1],
                  [0, 0, 0, 3, 1, 2], [0, 0, 0, 2, 1, 2]])
func partialOversizedAndMalformedFramesFail(_ bytes: [UInt8]) throws {
    let (stream, output) = try loopback()
    try output.write(contentsOf: Data(bytes))
    try output.close()
    #expect(throws: (any Error).self) { try stream.receive(Reply.self) }
}

@Test func lostPeerReportsAnErrorInsteadOfSIGPIPE() throws {
    let (stream, _) = try loopback()
    try stream.input.close()
    #expect(throws: (any Error).self) { try stream.send(Inquiry.prepare) }
}
