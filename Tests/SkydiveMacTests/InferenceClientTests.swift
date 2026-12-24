import Foundation
import SkydiveCore
import SkydiveGemma
import Testing
@testable import SkydiveMac

@Test func onlySafeCompleteNativeTextCanAnswerWithoutAnImage() throws {
    let app = App("Fixture", bundle: "test.Fields")
    let rect = CGRect(x: 0, y: 0, width: 200, height: 70)
    let label = "Build number: 7625"
    let question = "What is the build number?"
    let value = Control(1, role: "AXStaticText", label: label, rect: rect)
    let screen = Screen(app: app, bounds: rect, controls: [value])
    #expect(screen.nativeValue(for: question) == "7625")
    for blocked in [Screen(app: app, bounds: rect, controls: [value], secure: true),
                    Screen(app: app, bounds: rect, controls: [value], containsSecrets: true),
                    Screen(app: app, bounds: rect, controls: [value], scanComplete: false)] {
        #expect(blocked.valueQuestion(question) == nil)
    }
    for control in [Control(1, role: "AXTextField", label: label, rect: rect),
                    Control(1, role: "AXStaticText", label: label, rect: rect, source: .vision),
                    Control(1, role: "AXStaticText", label: label, rect: rect.offsetBy(dx: 2, dy: 0))] {
        #expect(Screen(app: app, bounds: rect, controls: [control]).nativeValue(for: question) == nil)
    }
    #expect(screen.valueQuestion("What is the verification code?") == nil)
    let read = try #require(screen.valueQuestion(question))
    let request = Inquiry.answer(Data(), question: "Test", limit: 64, read: read)
    #expect(request.mayLoadModel)
    #expect(!request.loadedModel(with: .readValue("7625")))
    #expect(request.loadedModel(with: .answer("7625")))
}

@Test func nativeRowsUseVisibleTextOnlyAndRequireTheSameLayoutAsVision() {
    let app = App("Fixture", bundle: "test.Fields")
    let bounds = CGRect(x: 40, y: 30, width: 600, height: 400)
    func cell(_ text: String, _ x: CGFloat, _ y: CGFloat, role: String = "AXStaticText") -> Control {
        Control(Int(x + y), role: role, label: text, rect: CGRect(x: x, y: y, width: 124, height: 22))
    }
    let a = cell("Build 42", 80, 110), b = cell("Build 43", 80, 150)
    let x = cell("Not running", 240, 110), y = cell("Running", 240, 150)
    let question = "Which build is running?"
    let visible = Screen(app: app, bounds: bounds, controls: [b, a, x, y])
    #expect(visible.nativeValue(for: question) == "Build 43")
    #expect(visible.nativeValue(for: "Which build is not running?") == "Build 42")
    for screen in [
        Screen(app: app, bounds: bounds, controls: [b, a, x, y], containsSecrets: true),
        Screen(app: app, bounds: bounds, controls: [b, a, x, y], scanComplete: false),
        Screen(app: app, bounds: bounds, controls: [a, x, y, cell("Build 43", 80, 150, role: "AXTextField")])
    ] {
        #expect(screen.nativeValue(for: question) == nil)
    }
}

@Test func missingSwitchEvidenceAndUnsupportedWorkDoNotWakeTheModel() async throws {
    let intelligence = LocalIntelligence(executable: URL(filePath: "/nonexistent/SkydiveEngine"))
    let screen = Screen(app: App("Settings", bundle: "test.synthetic"))
    for prompt in ["Which switches are off?", "Is the Music toggle on?"] {
        #expect(try await intelligence.answer(prompt, image: nil, screen: screen).contains("can’t reliably read"))
    }
    #expect(try await intelligence.classify("Schedule a lunch for tomorrow", in: "Calendar") == nil)
}

// Private fixtures, with no device, model, or window.
private func fixture(_ script: String) throws -> URL {
    let child = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try Data(("#!/bin/bash\n" + script).utf8).write(to: child)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: child.path)
    return child
}

private func frame(_ reply: Reply, to file: URL) throws {
    let pipe = Pipe()
    let messages = try Messages(input: pipe.fileHandleForReading, output: pipe.fileHandleForWriting)
    try messages.send(reply)
    try pipe.fileHandleForWriting.close()
    try #require(try pipe.fileHandleForReading.readToEnd()).write(to: file)
}

@Test func textRecognitionLeavesTheFirstModelLoadOnItsColdDeadline() async throws {
    // Verify the selected budgets, not how fast macOS starts a child
    // process. Separate stalled-read/write tests exercise the real timer.
    let child = try fixture("/bin/cat \"$0.ocr\" \"$0.model\"\nexec /bin/cat >/dev/null\n")
    let ocr = child.appendingPathExtension("ocr"), model = child.appendingPathExtension("model")
    defer { for file in [child, ocr, model] { try? FileManager.default.removeItem(at: file) } }
    try frame(.point(nil), to: ocr)
    try frame(.ready, to: model)
    let client = InferenceClient(executable: child)
    let read = Inquiry.highlightedRow(Data())
    #expect(await client.timeout(for: read) == 60)
    guard case .point(nil) = try await client.call(read) else { Issue.record("Unexpected OCR response"); return }
    #expect(await client.timeout(for: .loadWeights) == 360)
    guard case .ready = try await client.call(.loadWeights) else { Issue.record("Unexpected model response"); return }
    #expect(await client.timeout(for: .loadWeights) == 60)
    await client.release()
    #expect(await client.timeout(for: .loadWeights) == 360)
}

@Test(arguments: [false, true])
func stalledInferenceCannotBlockCorrections(cancel: Bool) async throws {
    let child = try fixture("trap '' TERM\nexec /bin/sleep 6\n")
    defer { try? FileManager.default.removeItem(at: child) }
    let client = InferenceClient(executable: child, startupTimeout: cancel ? 8 : 0.4)
    let started = ContinuousClock.now
    // Test both a blocked large write and a blocked read.
    let job = Task { try await client.call(cancel ? .locate(Data(count: 400_000), label: "Save") : .prepare) }
    if cancel {
        try await Task.sleep(for: .milliseconds(225))
        job.cancel()
        await #expect(throws: CancellationError.self) { try await job.value }
    } else {
        await #expect(throws: Guidance.self) { try await job.value }
    }
    guard case .ready = try await client.call(.forget) else { Issue.record("Reopened failed helper"); return }
    #expect(started.duration(to: .now) < .seconds(3))
}

@Test func aReplyProducedOnlyAfterTheDeadlineCannotSucceed() async throws {
    let child = try fixture("""
        trap '/bin/cat "$0.reply"; exit 0' TERM
        for i in {1..120}; do /bin/sleep 0.02; done
        """)
    let file = child.appendingPathExtension("reply")
    defer {
        try? FileManager.default.removeItem(at: child)
        try? FileManager.default.removeItem(at: file)
    }
    try frame(.ready, to: file)
    let client = InferenceClient(executable: child, startupTimeout: 0.4)
    await #expect(throws: Guidance.self) { try await client.call(.prepare) }
    guard case .ready = try await client.call(.forget) else { Issue.record("Reused expired helper"); return }
}

@Test func unexpectedExitCanBeRetried() async throws {
    let client = InferenceClient(executable: URL(filePath: "/usr/bin/true"))
    for _ in 0..<2 {
        await #expect(throws: Guidance.self) { try await client.call(.prepare) }
    }
}
