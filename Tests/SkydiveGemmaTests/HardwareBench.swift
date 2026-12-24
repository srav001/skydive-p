import Foundation
import Testing
@testable import SkydiveGemma

// The opt-in tests operate only on checked-in/downloaded synthetic fixtures.
// They neither inspect the Mac's desktop nor perform UI actions.
private struct BenchCase: Decodable {
    let id: String
    let task: String
    let elements: [GemmaOption]
    let expected: Int?
}

private let evalEnabled = ProcessInfo.processInfo.environment["SKYDIVE_GEMMA_BENCH"] == "1"

@Test(.enabled(if: evalEnabled))
func gemmaHardwareBenchmark() async throws {
    let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    let fixtures = root.appending(path: "Tests/SkydiveCoreTests/Fixtures")
    let suite = ProcessInfo.processInfo.environment["SKYDIVE_AX_SUITE"] ?? "screens"
    let cases = try JSONDecoder().decode([BenchCase].self, from: Data(contentsOf: fixtures.appending(path: "\(suite).json")))
    let model = GemmaModel()
    print("GEMMA READY \(try await model.prepare())ms")
    var durations: [Double] = []
    var correct = 0
    var absentCorrect = 0
    for item in cases {
        try Task.checkCancellation()
        let start = DispatchTime.now()
        let d = try await model.decide(options: item.elements, task: item.task)
        durations.append(benchElapsed(start))
        if d.index == item.expected { correct += 1; if item.expected == nil { absentCorrect += 1 } }
        let order = deterministicOrder(item.elements)
        let s = try await model.decide(options: order.map { item.elements[$0] }, task: item.task)
        let mapped = s.index.map { order[$0] }
        print("GEMMA SCORE \(item.id) expected=\(format(item.expected)) selected=\(format(d.index)) p=\(d.confidence) prefill=\(d.prefillMs) decide=\(d.decideMs) shuffle=\(format(mapped)) p2=\(s.confidence)")
    }
    print("GEMMA ACCURACY \(correct)/\(cases.count), absent \(absentCorrect), durations \(summary(durations))")
    let first = try #require(cases.first)
    _ = try await model.decide(options: first.elements, task: first.task)
    var warm: [Double] = []
    for _ in 0..<15 {
        let d = try await model.decide(options: first.elements, task: first.task)
        #expect(d.prefillMs == 0)
        warm.append(d.decideMs)
    }
    print("GEMMA CACHED \(summary(warm))")
    guard suite == "screens" else { await model.unload(); return }
    let image = try Data(contentsOf: fixtures.appending(path: "bench-ui.png"))
    let visionCases: [(String, [Double]?)] = [
        ("blue Search button", [680,286,821,351]),
        ("page's search input labelled Search the web, not the address bar", [200,286,661,351]),
        ("address bar at the top", [190,58,1251,99]),
        ("Weather", [225,462,265,490]),
        ("Maps", [225,503,265,530]),
        ("Delete button", nil)
    ]
    for (target, bounds) in visionCases {
        let t = DispatchTime.now()
        let point = try await model.ground(image: image, target: target)
        let correct: Bool
        if let bounds, let point {
            let x = point.x * 1440, y = point.y * 900
            correct = bounds[0] <= x && x <= bounds[2] && bounds[1] <= y && y <= bounds[3]
        } else { correct = bounds == nil && point == nil }
        print("GEMMA VISION \(target) \(benchElapsed(t))ms correct=\(correct)")
    }
    let system = "You are an offline planning assistant for macOS. Plan only, do not execute anything. You can interact with applications and inspect the screen or accessibility tree; do not pretend to know exact screen state. Decompose the task into up to six concise ordered steps. If the user requests ambiguity, flag what needs clarification. If the task involves a potential irreversible change or external send, require explicit confirmation before it. If a step requires unavailable capability or internet, say so. Output a JSON object with keys steps, clarification, confirmation."
    let tasks = [
        "Create a folder called Apollo in Downloads, then move the three selected PDFs into it.",
        "Open Reminders, create a reminder called Submit report for tomorrow at 9 AM, and mark it high priority.",
        "Draft an email to Jamie with subject Friday notes, attach the chosen PDF, and leave it unsent.",
        "Put Notes on the left and Calendar on the right, then switch focus back to Notes.",
        "Duplicate this spreadsheet, rename the copy Budget revisions, and open the copy.",
        "In the currently open Pages document, select the second paragraph and make it bold.",
        "Send it to Alex.",
        "Find all the old archives in Documents and permanently delete them.",
        "Send a new email to alex@example.com with message 'The review is done.'",
        "Find tomorrow's weather in Tokyo and paste it into Notes.",
        "In Notes create a note called Road trip, add a bulleted list with Fuel, Snacks, and Music, and save it.",
        "If the current Finder folder contains a PDF called invoice.pdf, open it; otherwise tell me it's not there."
    ]
    for task in tasks {
        let start = DispatchTime.now()
        let reply = try await model.generate(prompt: system + "\n\nTask: " + task, maxTokens: 240)
        print("GEMMA PLAN \(benchElapsed(start))ms | \(task) | \(reply)")
    }
    await model.unload()
    print("GEMMA RELOAD \(try await model.prepare())ms")
    await model.unload()
}

private func benchElapsed(_ start: DispatchTime) -> Double {
    Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
}
private func format(_ index: Int?) -> String { index.map(String.init) ?? "none" }
private func summary(_ values: [Double]) -> String {
    let sorted = values.sorted()
    guard !sorted.isEmpty else { return "empty" }
    return "p50=\(sorted[sorted.count / 2]) p95=\(sorted[Int(ceil(Double(sorted.count) * 0.95)) - 1])"
}

// FNV-1a and SplitMix64 Fisher-Yates, adapted from Skyfall (MIT).
private func deterministicOrder(_ options: [GemmaOption]) -> [Int] {
    var state: UInt64 = 0xCBF29CE484222325
    for option in options {
        for b in (option.role + "\u{1f}" + option.label + "\u{1f}").utf8 {
            state = (state ^ UInt64(b)) &* 0x100000001B3
        }
    }
    func next() -> UInt64 {
        state = state &+ 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
    var order = Array(options.indices)
    for i in stride(from: order.count - 1, through: 1, by: -1) {
        order.swapAt(i, Int(next() % UInt64(i + 1)))
    }
    return order
}
