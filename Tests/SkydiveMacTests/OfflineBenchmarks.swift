import Foundation
import ImageIO
import Testing
import SkydiveCore
@testable import SkydiveMac

// Never read the current desktop, open applications, or generate input here.
// All screen labels, model prompts, and image pixels are synthetic.
private let bench = ProcessInfo.processInfo.environment["SKYDIVE_MODEL_BENCH"] == "1"
private let directory = URL(filePath: FileManager.default.currentDirectoryPath)
    .appending(path: "Tests/SkydiveCoreTests/Fixtures")

private struct Trial: Decodable {
    struct Element: Decodable { let label: String; let role: String }
    let app: String
    let id: String
    let task: String
    let elements: [Element]
    let expected: Int?
}

private func stats(_ measurements: [Double]) -> String {
    let ordered = measurements.sorted()
    return "p50=\(ordered[ordered.count / 2]) p95=\(ordered[Int(ceil(Double(ordered.count) * 0.95)) - 1]) ms"
}
private func elapsed(_ start: DispatchTime) -> Double {
    Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
}

@Test(.enabled(if: bench))
func offlineIntelligence() async throws {
    let executable = URL(filePath: ProcessInfo.processInfo.environment["SKYDIVE_TEST_ENGINE"] ?? ".build/release/SkydiveEngine")
    if ProcessInfo.processInfo.environment["SKYDIVE_PLANNING_ONLY"] == "1" {
        try await workflowSelection(executable)
        return
    }
    let brain = LocalIntelligence(executable: executable)
    let load = DispatchTime.now()
    try await brain.prepare()
    print("LOCAL load=\(elapsed(load)) ms")
    if ProcessInfo.processInfo.environment["SKYDIVE_VISUAL_ONLY"] == "1" {
        try await visualWindows(using: brain)
        await brain.releaseIfIdle()
        return
    }
    let selectionOnly = ProcessInfo.processInfo.environment["SKYDIVE_SELECTION_ONLY"] == "1"
    for suite in selectionOnly ? ["unseen"] : ["screens", "holdout", "unseen", "validation"] {
        let data = try Data(contentsOf: directory.appending(path: "\(suite).json"))
        let cases = try JSONDecoder().decode([Trial].self, from: data)
        var times = [Double]()
        var correct = 0, wrong = 0, missed = 0, absent = 0, absentOK = 0
        for item in cases {
            let controls = item.elements.enumerated().map {
                Control($0.offset, role: $0.element.role, label: $0.element.label)
            }
            let start = DispatchTime.now()
            let choice = try await brain.select(item.task, in: item.app, among: controls)
            let selected = choice.confidence >= 0.85 ? choice.index : nil
            times.append(elapsed(start))
            if item.expected == nil {
                absent += 1
                if selected == nil { absentOK += 1 }
            }
            if selected == item.expected { correct += 1 }
            else if selected == nil { missed += 1 }
            else { wrong += 1 }
            print("DECISION \(item.id) got=\(selected ?? -1) expected=\(item.expected ?? -1) p=\(choice.confidence) ms=\(times.last!)")
        }
        print("LOCAL \(suite) correct=\(correct)/\(cases.count) absent=\(absentOK)/\(absent) missed=\(missed) wrong=\(wrong) \(stats(times))")
        #expect(correct + missed + wrong == cases.count)
        #expect(correct * 4 >= cases.count * 3)
        #expect(absentOK * 5 >= absent * 4)
    }

    if selectionOnly {
        await brain.releaseIfIdle()
        return
    }
    try await visualWindows(using: brain)
    await brain.releaseIfIdle()
    try await workflowSelection(executable)
}

private func workflowSelection(_ executable: URL) async throws {
    let tasks = [
        "In Notes, make a note that says Buy milk",
        "Put Friday notes in a new TextEdit document",
        "In Finder, select all then copy the selection",
        "Search for green buildings in a new browser tab",
        "Draft an email to Jamie with subject Friday notes and leave it unsent",
        "Duplicate the selected spreadsheet, then rename the copy Budget revisions",
        "In Notes select all text and copy it to a new TextEdit document",
        "Send it to Alex",
        "Find tomorrow’s weather and paste it in Notes",
        "Open a new tab and go to https://example.org",
        "Make a reminder called Submit report for tomorrow at 9 AM",
        "Rename the current file to Review"
    ]
    let supported: [Int: [Command]] = [
        0: [.open("Notes"), .key(.new), .type("Buy milk", field: nil)],
        1: [.open("TextEdit"), .key(.new), .type("Friday notes", field: nil)],
        2: [.key(.selectAll), .key(.copy)],
        3: [.open("Ardia"), .key(.newTab), .search("green buildings", web: true)],
        6: [.open("Notes"), .key(.selectAll), .key(.copy), .open("TextEdit"), .key(.new), .key(.paste)],
        9: [.open("Ardia"), .key(.newTab), .key(.address), .type("https://example.org", field: nil), .key(.enter)]
    ]
    for route in [LocalIntelligence.Planning.system, .gemma] {
        let brain = LocalIntelligence(executable: executable, planning: route)
        if route == .gemma { try await brain.prepare() }
        var times = [Double](), skipped = [Double](), complete = 0
        for (index, task) in tasks.enumerated() {
            let start = DispatchTime.now()
            let workflow = try await brain.classify(task, in: "Finder")
            let steps = workflow?.commands(for: task, active: "Finder") ?? []
            let ms = elapsed(start)
            if Workflow.candidates(for: task).isEmpty { skipped.append(ms) } else { times.append(ms) }
            if !steps.isEmpty {
                #expect(steps == supported[index], "Incorrect or partial workflow: \(task)")
                if steps == supported[index] { complete += 1 }
            }
            print("PLAN \(task) | \(steps) | \(ms) ms")
        }
        #expect(complete >= 3)
        #expect(skipped.count == tasks.count - supported.count)
        print("LOCAL planning route=\(route) complete=\(complete)/\(supported.count) \(stats(times))")
        print("LOCAL unsupported n=\(skipped.count) \(stats(skipped))")
        await brain.releaseIfIdle()
    }
}

private struct QuestionSet: Decodable {
    struct Question: Decodable { let question: String; let keywords: [[String]] }
    let app: String
    let image: String
    let questions: [Question]
}

private func visualWindows(using brain: LocalIntelligence) async throws {
    for prefix in ["", "native-"] {
        try await visualTargets(using: brain, prefix: prefix)
        try await visualQuestions(using: brain, prefix: prefix)
    }
    let screen = Screen(app: App("Recorder", bundle: "test.recorder"))
    for (file, expected) in [("switches-light", "On: Show short titles"),
                             ("switches-dark", "On: Compact mode, Hide older recordings, Show short titles")] {
        let image = try Data(contentsOf: directory.appending(path: file + ".png"))
        #expect(try await brain.answer("Which of the four switches are on?", image: image, screen: screen) == expected)
        #expect(try await brain.answer("Which switches are on?", image: image, screen: screen)
            == "Of the 4 switches I could read:\n" + expected)
        #expect(try await brain.answer("Is the Show short titles switch on?", image: image, screen: screen)
            == "Yes. Show short titles is on.")
        #expect(try await brain.answer("Which of the five toggles is off?", image: image, screen: screen)
            .contains("can’t reliably read"))
    }
}

private func visualQuestions(using brain: LocalIntelligence, prefix: String) async throws {
    let data = try Data(contentsOf: directory.appending(path: prefix + "questions.json"))
    let windows = try JSONDecoder().decode([QuestionSet].self, from: data)
    var times = [Double](), hits = 0
    for window in windows {
        let app = App(window.app, bundle: window.app == "Ardia" ? "com.ardia.browser" : "test.fixture")
        let image = try Data(contentsOf: directory.appending(path: window.image))
        for item in window.questions {
            let start = DispatchTime.now()
            let answer = try await brain.answer(item.question, image: image, screen: Screen(app: app))
            times.append(elapsed(start))
            let normalized = " " + answer.words + " "
            let hit = item.keywords.allSatisfy { alternatives in
                alternatives.contains { normalized.contains(" " + $0.words + " ") }
            }
            if hit { hits += 1 }
            print("VISUAL-QA matched=\(hit) ms=\(times.last!) \(item.question) → \(answer)")
            #expect(!answer.isEmpty)
        }
    }
    print("LOCAL \(prefix)visual-qa keywords=\(hits)/\(times.count) \(stats(times))")
    #expect(hits * 10 >= times.count * 9)
}

private struct VisualTarget: Decodable {
    let file: String
    let label: String
    let box: [Double]?
}

private func visualTargets(using brain: LocalIntelligence, prefix: String) async throws {
    let data = try Data(contentsOf: directory.appending(path: prefix + "targets.json"))
    let requests = try JSONDecoder().decode([VisualTarget].self, from: data)
    var times = [Double](), ocr = [Double](), vision = [Double]()
    var correct = 0, absent = 0, falseMatches = 0
    for test in requests {
        let data = try Data(contentsOf: directory.appending(path: test.file + ".png"))
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let window = WindowImage(image: image, bounds: CGRect(x: 0, y: 0, width: image.width, height: image.height), id: 1)
        let t = DispatchTime.now()
        let control = try await brain.locate(test.label, in: window)
        let ms = elapsed(t)
        times.append(ms)
        if control?.source == .ocr { ocr.append(ms) } else { vision.append(ms) }
        let pass: Bool
        if let b = test.box {
            try #require(b.count == 4)
            let box = CGRect(x: b[0], y: b[1], width: b[2], height: b[3])
            pass = control.map { box.contains($0.rect.center) } ?? false
        } else {
            absent += 1
            pass = control == nil
            if !pass { falseMatches += 1 }
        }
        if pass { correct += 1 }
        let point = control.map { "\(Int($0.rect.midX)),\(Int($0.rect.midY))" } ?? "-"
        print("GROUND \(test.label) ok=\(pass) source=\(control?.source.rawValue ?? "-") xy=\(point) ms=\(ms)")
    }
    print("LOCAL \(prefix)grounding correct=\(correct)/\(times.count) missing=\(absent) falseHits=\(falseMatches) \(stats(times))")
    if !ocr.isEmpty { print("LOCAL \(prefix)OCR n=\(ocr.count) \(stats(ocr))") }
    if !vision.isEmpty { print("LOCAL \(prefix)vision n=\(vision.count) \(stats(vision))") }
    #expect(correct * 10 >= times.count * 9)
    #expect(falseMatches == 0)
}
