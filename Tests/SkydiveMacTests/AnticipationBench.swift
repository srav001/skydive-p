import Foundation
import Testing
import SkydiveCore
import SkydiveGemma
@testable import SkydiveMac

/// Synthetic questions, no active workspace, camera, keyboard, microphone,
/// screenshot or clipboard. Each cold sample has a *new* inference process.
private let enabled = ProcessInfo.processInfo.environment["SKYDIVE_PREDICT_BENCH"] == "1"

/// A typing delay doesn't mean speculation ran. Observe the real request
/// without bypassing the application's power source and thermal policy.
private actor MeasuredClient: InferenceService {
    let client: InferenceClient
    private(set) var started = false
    init(_ executable: URL) { client = InferenceClient(executable: executable) }
    func release() async { await client.release() }
    func call(_ job: Inquiry) async throws -> Reply {
        if case .loadWeights = job { started = true }
        return try await client.call(job)
    }
}

@Test(.enabled(if: enabled)) func coldAndAnticipatedImageLatency() async throws {
    let exe = URL(filePath: try #require(ProcessInfo.processInfo.environment["SKYDIVE_TEST_ENGINE"]))
    let root = URL(filePath: "Tests/SkydiveCoreTests/Fixtures")
    let data = try Data(contentsOf: root.appending(path: "recorder.png"))
    let screen = Screen(app: App("Field Recorder", bundle: "test.recorder"))
    let prompts = ["What is the sample rate?", "What sampling rate does the recorder show on screen?",
                   "What sample rate is shown in the recording settings?"]
    var cold = [Double](), afterTyping = [Double](), warm = [Double]()
    var starts = 0
    for (i, prompt) in prompts.enumerated() {
        try #require(ScreenDemand.likely(prompt))
        for lead in (i % 2 == 0 ? [0, 4500] : [4500, 0]) {
            let client = MeasuredClient(exe)
            let brain = LocalIntelligence(model: client)
            let forecast = lead == 0 ? nil : Task { await brain.anticipateScreen(whileTyping: true) }
            try await Task.sleep(for: .milliseconds(lead))
            if await client.started { starts += 1 }
            for round in 0..<2 {
                let submit = ContinuousClock.now
                let answer = try await brain.answer(prompt, image: data, screen: screen)
                let elapsed = (ContinuousClock.now - submit) / .milliseconds(1)
                let match = ["48,000", "48000", "48 khz", "48khz"].contains { answer.lowercased().contains($0) }
                print("PREDICT run=\(i) lead=\(lead) warm=\(round > 0) elapsed=\(elapsed) ms correct=\(match)")
                #expect(match)
                if round > 0 { warm.append(elapsed) }
                else if lead > 0 { afterTyping.append(elapsed) }
                else { cold.append(elapsed) }
                forecast?.cancel()
                await forecast?.value
                await brain.forgetScreen()
            }
            await brain.releaseIfIdle()
        }
    }
    print("PREDICT medians cold=\(cold.sorted()[1]) afterTyping=\(afterTyping.sorted()[1]) warm=\(warm.sorted()[3]) ms preloads=\(starts)/\(afterTyping.count)")
}
