import CohereMetal
import Darwin
import Foundation
import Metal
import Testing
@testable import SkydiveSpeech

private func cpuSeconds() -> Double {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
        + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
}

private func footprintMiB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
}

private func milliseconds(_ duration: Duration) -> Double { Double(duration / .microseconds(1)) / 1000 }
private func canonical(_ text: String) -> String {
    text.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ")
}

@Suite(.serialized)
@MainActor
struct NanoReplayTests {
    /// Existing recorded fixtures only, never a microphone. Compare the same
    /// samples against the pinned engine's own single-pass chunk boundaries.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SKYDIVE_SECTION_FIXTURES"] != nil))
    func longRecordingReplay() async throws {
        let env = ProcessInfo.processInfo.environment
        let root = URL(filePath: try #require(env["SKYDIVE_SECTION_FIXTURES"]))
        let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "aiff" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        let clips = try files.map { try AudioLoader.load16kMono(url: $0) }
        try #require(!clips.isEmpty && clips.allSatisfy { !$0.isEmpty })
        let seconds = min(590, max(36, Int(env["SKYDIVE_SECTION_SECONDS"] ?? "") ?? 75))
        var full = [Float]()
        full.reserveCapacity(seconds * 16_000)
        var index = 0
        while full.count < seconds * 16_000 {
            full.append(contentsOf: clips[index % clips.count].prefix(seconds * 16_000 - full.count))
            index += 1
        }
        let folder = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".cache/cohere-metal/nano-q8q4")
        let engine = NanoEngine(folder: folder)
        let capture = ReplayCapture()
        let input = SpeechInput(capture: capture, engine: engine, modelFolder: folder)
        var transcripts = [String]()
        input.onTranscript = { transcripts.append($0) }
        input.onError = { Issue.record("Local replay error: \($0)") }
        defer { input.cancel() }
        try await engine.load()
        _ = try await engine.transcribe(clips[0])
        let baseline = ContinuousClock.now
        let reference = try await engine.transcribe(full)
        let single = milliseconds(.now - baseline)
        try #require(!reference.isEmpty)
        input.start()
        let start = ContinuousClock.now
        let rate = env["SKYDIVE_SECTION_REALTIME"] == "1" ? 1 : 10
        for i in stride(from: 0, to: full.count, by: 320) {
            let next = min(i + 320, full.count)
            try await Task.sleep(until: start + .nanoseconds(Int64(next * 62_500 / rate)), clock: .continuous)
            capture.feed(Array(full[i..<next]))
        }
        #expect(transcripts.isEmpty)
        let stop = ContinuousClock.now
        input.finish()
        while input.status != .idle && .now - stop < .seconds(15) { try await Task.sleep(for: .milliseconds(1)) }
        let streamed = milliseconds(.now - stop)
        #expect(input.status == .idle && !capture.running)
        #expect(transcripts == [reference])
        print("LIVE-SECTIONS duration=\(seconds)s rate=\(rate)x words=\(reference.split(separator: " ").count) single=\(single)ms stop=\(streamed)ms")
        await engine.unload()
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["SKYDIVE_SPEECH_FIXTURES"] != nil))
    func nanoReplay() async throws {
        let environment = ProcessInfo.processInfo.environment
        let fixtures = try #require(environment["SKYDIVE_SPEECH_FIXTURES"])
        let folder = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: ".cache/cohere-metal/nano-q8q4", directoryHint: .isDirectory)
        let engine = NanoEngine(folder: folder)
        let capture = ReplayCapture()
        let realExpiry = environment["SKYDIVE_SPEECH_LONG_EXPIRY"] == "1"
        let input = SpeechInput(capture: capture, engine: engine, modelFolder: folder,
                                expiry: realExpiry ? .seconds(120) : .seconds(2))
        var transcripts: [(text: String, at: ContinuousClock.Instant)] = []
        var onset: ContinuousClock.Instant?
        var errors: [String] = []
        input.onTranscript = { transcripts.append(($0, .now)) }
        input.onSpeechStart = { _ in onset = .now }
        input.onError = { errors.append($0.localizedDescription) }

        let device = MTLCreateSystemDefaultDevice()!
        func memory(_ label: String) {
            print(String(format: "MEM %@ %.2f MiB footprint, %.2f MiB Metal allocated",
                         label, footprintMiB(), Double(device.currentAllocatedSize) / 1_048_576))
        }
        memory("initial")
        let idleStart = ContinuousClock.now, idleCPU = cpuSeconds()
        try await Task.sleep(for: .seconds(1))
        print(String(format: "CPU initial-idle %.4f%%", 100 * (cpuSeconds() - idleCPU) / ((ContinuousClock.now - idleStart) / .seconds(1))))

        if environment["SKYDIVE_SPEECH_PRIME"] == "1" {
            let began = ContinuousClock.now
            try await input.prepareSpeechModel()
            print(String(format: "PRIME %.1f ms", milliseconds(ContinuousClock.now - began)))
            #expect(!(await engine.transcriber.isLoaded))
            #expect(!capture.running)
            memory("primed-unloaded")
        }

        let phrases = ["Stop", "Yes", "No", "Go", "Open settings", "Show my recent files", "Run the tests",
                       "What did you find?", "Cancel that", "Keep going", "Please pause for a moment",
                       "The quick brown fox jumps over the lazy dog."]
        var clips: [(String, [Float])] = []
        for phrase in phrases {
            let url = URL(fileURLWithPath: fixtures).appending(path: phrase + ".aiff")
            let samples = try AudioLoader.load16kMono(url: url)
            clips.append((phrase, samples))
        }

        func replay(_ samples: [Float]) async throws {
            let begin = ContinuousClock.now
            for i in stride(from: 0, to: samples.count, by: 320) {
                let target = begin + .microseconds(Int64(i) * 1_000_000 / 16_000)
                try await Task.sleep(until: target, clock: .continuous)
                capture.feed(Array(samples[i..<min(i + 320, samples.count)]))
            }
        }

        var correct = 0
        var timings: [Double] = []
        for (i, clip) in clips.enumerated() {
            let before = transcripts.count
            let started = ContinuousClock.now
            let cpu = cpuSeconds()
            input.start()
            try await replay(clip.1)
            let stopped = ContinuousClock.now
            input.finish()
            #expect(await eventually(.seconds(20)) { input.status == .idle })
            let result = transcripts.count > before ? transcripts[before] : ("", ContinuousClock.now)
            let ms = milliseconds(result.1 - stopped)
            let duration = result.1 - started
            let success = canonical(result.0) == canonical(clip.0)
            if success { correct += 1 }
            if i > 0 { timings.append(ms) }
            print(String(format: "MANUAL %@ → %@ | %.1f ms stop-to-text | %.2f%% CPU | %@",
                         clip.0, result.0, ms, 100 * (cpuSeconds() - cpu) / (duration / .seconds(1)), success ? "OK" : "FAIL"))
            if i == 0 { memory("first-retained") }
        }
        print("MANUAL accuracy \(correct)/\(clips.count), warm median \(timings.sorted()[timings.count / 2]) ms")
        #expect(correct == clips.count)
        #expect(errors.isEmpty)

        input.start(continuous: true)
        #expect(await eventually { await engine.transcriber.isLoaded })
        let beforeSilence = transcripts.count
        try await replay([Float](repeating: 0, count: 8_000))
        #expect(transcripts.count == beforeSilence)
        var continuousCorrect = 0
        for clip in clips {
            let before = transcripts.count
            onset = nil
            let start = ContinuousClock.now
            try await replay(clip.1)
            let end = ContinuousClock.now
            // Feed a full pause after the utterance (files already contain varying amounts of trailing silence).
            try await replay([Float](repeating: 0, count: 7_040))
            #expect(await eventually(.seconds(5)) { transcripts.count > before })
            let result = transcripts.count > before ? transcripts[before] : ("", ContinuousClock.now)
            let success = canonical(clip.0) == canonical(result.0)
            if success { continuousCorrect += 1 }
            print(String(format: "AUTO %@ → %@ | %.1f ms clip-end-to-text | %.1f ms clip-start-to-onset | %@",
                         clip.0, result.0, milliseconds(result.1 - end),
                         onset.map { milliseconds($0 - start) } ?? -1, success ? "OK" : "FAIL"))
        }
        #expect(continuousCorrect == clips.count)
        #expect(errors.isEmpty)
        memory("continuous-active")

        // Capture realistic low-volume speech mixed with a reproducible broadband background.
        var state: UInt32 = 123
        func noise(_ count: Int, amplitude: Float = 0.008) -> [Float] {
            (0..<count).map { _ in
                state = 1664525 &* state &+ 1013904223
                return (Float(state) / Float(UInt32.max) - 0.5) * 2 * amplitude
            }
        }
        let beforeNoise = transcripts.count
        try await replay(noise(16_000))
        #expect(transcripts.count == beforeNoise)
        var noisyCorrect = 0
        for clip in clips.prefix(4) {
            let before = transcripts.count
            let mixed = zip(clip.1.map { $0 * 0.1 }, noise(clip.1.count)).map(+)
            try await replay(mixed + noise(8_000))
            #expect(await eventually(.seconds(5)) { transcripts.count > before })
            let result = transcripts.count > before ? transcripts[before].text : ""
            let success = canonical(clip.0) == canonical(result)
            if success { noisyCorrect += 1 }
            print("NOISY \(clip.0) → \(result) | \(success ? "OK" : "FAIL")")
        }
        #expect(noisyCorrect == 4)
        input.finish()
        #expect(await eventually { input.status == .idle })
        let retained = ContinuousClock.now
        let retainedCPU = cpuSeconds()
        let beforeWait = transcripts.count
        try await Task.sleep(for: realExpiry ? .seconds(110) : .milliseconds(750))
        #expect(await engine.transcriber.isLoaded)
        print(String(format: "CPU retained-idle %.4f%%", 100 * (cpuSeconds() - retainedCPU) / ((ContinuousClock.now - retained) / .seconds(1))))
        #expect(await eventually(realExpiry ? .seconds(16) : .seconds(3)) { !(await engine.transcriber.isLoaded) })
        print(String(format: "UNLOAD %.1f ms after session ended", milliseconds(ContinuousClock.now - retained)))
        #expect(transcripts.count == beforeWait)
        memory("unloaded")
        input.start()
        try await replay(clips[1].1)
        input.finish()
        #expect(await eventually(.seconds(20)) { input.status == .idle })
        #expect(transcripts.count == beforeWait + 1)
        #expect(canonical(transcripts.last?.text ?? "") == "yes")
        input.start()
        capture.feed(clips[0].1)
        input.finish()
        input.cancel()
        try await Task.sleep(for: .milliseconds(200))
        #expect(transcripts.count == beforeWait + 1)
        #expect(input.status == .idle)
    }
}
