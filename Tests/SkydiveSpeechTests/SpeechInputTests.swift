import Foundation
import Testing
@testable import SkydiveSpeech

@MainActor
final class ReplayCapture: SpeechCapture {
    var onAvailable: (() -> Void)?
    var firstSampleTime: ContinuousClock.Instant?
    private var pending: [Float] = []
    private(set) var running = false
    var startError: (any Error)?
    var drainError: (any Error)?

    func prepare() throws {}
    func start() throws {
        if let startError { throw startError }
        pending.removeAll()
        running = true
    }
    func stop() { running = false }
    func drain(_ consume: (UnsafeBufferPointer<Float>) -> Void) throws {
        if let drainError { throw drainError }
        pending.withUnsafeBufferPointer(consume)
        pending.removeAll(keepingCapacity: true)
    }
    func feed(_ samples: [Float], notify: Bool = true) {
        guard running else { return }
        pending.append(contentsOf: samples)
        if notify { onAvailable?() }
    }
}

actor FakeEngine: SpeechEngine {
    private let script: [String]
    init(script: [String] = []) { self.script = script }
    private(set) var loaded = false
    private(set) var warm = false
    private(set) var unloads = 0
    private(set) var calls = 0
    private(set) var loading = false
    var loadDelay: Duration = .zero
    var latency: Duration = .milliseconds(10)
    var loadError: (any Error)?
    var failOnce = false
    var transcribeErrorOnce = false
    func configure(load: Duration = .zero, latency: Duration = .milliseconds(10),
                   error: (any Error)? = nil, failOnce: Bool = false, transcribeErrorOnce: Bool = false) {
        loadDelay = load
        self.latency = latency
        loadError = error
        self.failOnce = failOnce
        self.transcribeErrorOnce = transcribeErrorOnce
    }
    func load() async throws {
        loading = true
        defer { loading = false }
        try await Task.sleep(for: loadDelay)
        if let loadError {
            if failOnce { self.loadError = nil }
            throw loadError
        }
        loaded = true
    }
    func startWarm() { warm = true }
    func stopWarm() { warm = false }
    func transcribe(_ samples: [Float]) async throws -> String {
        calls += 1
        let index = calls
        try await Task.sleep(for: latency)
        if transcribeErrorOnce {
            transcribeErrorOnce = false
            throw SpeechError.audioFailure(-1)
        }
        return index <= script.count ? script[index - 1] : "command \(index)"
    }
    func unload() { loaded = false; warm = false; unloads += 1 }
}

func signal(_ frames: Int = 10, level: Float = 0.08) -> [Float] {
    (0..<(frames * 320)).map {
        level * sin(Float($0) * 0.12) * min(1, Float(frames * 320 - 1 - $0) / 160)
    }
}
func silence(_ frames: Int) -> [Float] { .init(repeating: 0, count: frames * 320) }

@MainActor
func eventually(_ timeout: Duration = .seconds(2), _ predicate: () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await predicate() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return await predicate()
}

@Suite
@MainActor
struct SpeechInputTests {
    @Test func quietRecognitionPreservesSignalAndBoundsContext() {
        let rate = SpeechSegmenter.sampleRate
        let short: [Float] = [0, -0.0125, 0.00625]
        let lifted = NanoEngine.recognitionSamples(short)
        let context = [Float](repeating: 0, count: rate * 3 / 10)
        #expect(lifted == [0, -0.125, 0.0625] + context)
        let syllable = NanoEngine.recognitionSamples(Array(repeating: -0.03125, count: rate - 1))
        #expect(syllable.count == rate)
        #expect(syllable.first == -0.25)
        #expect(syllable.last == 0)
        let longer = NanoEngine.recognitionSamples(Array(repeating: 0.03125, count: rate))
        #expect(longer.count == rate)
        #expect(longer.last == 0.25)
    }

    @Test func recognitionLeavesSilenceAndFullLevelAudioAlone() {
        for audio: [Float] in [[], [0, 0], [0.0009, -0.0009], [-0.05, 0.01], [0.08, -0.004], [0.9, -0.3]] {
            #expect(NanoEngine.recognitionSamples(audio) == audio)
        }
    }

    @Test(arguments: [SpeechInput.Budget.normal, .lowPower, .thermalLimit, .memoryPressure])
    func aDependentClauseCannotTurnItsSecondHalfIntoACommand(_ power: SpeechInput.Budget) async throws {
        let capture = ReplayCapture()
        let prefix = "If the connection drops.", suffix = "Cancel the operation."
        let engine = FakeEngine(script: [prefix, suffix])
        let input = SpeechInput(capture: capture, engine: engine)
        input.budget = power
        var transcripts = [String](), starts = [ContinuousClock.Instant]()
        capture.firstSampleTime = .now
        input.onTranscript = { transcripts.append($0) }
        input.onSpeechStart = { starts.append($0) }
        input.start(continuous: true)
        defer { input.cancel() }
        let first = signal() + silence(24)
        capture.feed(first)
        try #require(await eventually { await engine.calls == 1 })
        try await Task.sleep(for: .milliseconds(30))
        #expect(transcripts.isEmpty)
        capture.feed(signal() + silence(45))
        try #require(await eventually { transcripts == [prefix + " " + suffix] })
        #expect(starts.count == 2 && starts.first == starts.last)
    }

    @Test func dependentClausesExpireOnTheSampleClockAndNeverCrossSessions() async throws {
        let capture = ReplayCapture()
        let engine = FakeEngine(script: ["If the page loads,", "Actually.", "Stop."])
        let input = SpeechInput(capture: capture, engine: engine)
        var transcripts = [String]()
        input.onTranscript = { transcripts.append($0) }
        input.start(continuous: true)
        capture.feed(signal() + silence(44))
        try #require(await eventually { await engine.calls == 1 })
        try await Task.sleep(for: .milliseconds(30))
        #expect(transcripts.isEmpty)
        capture.feed(silence(1))
        try #require(await eventually { transcripts == ["If the page loads,"] })
        capture.feed(signal() + silence(20))
        try #require(await eventually { await engine.calls == 2 })
        try await Task.sleep(for: .milliseconds(30))
        input.cancel()
        input.start(continuous: true)
        capture.feed(signal() + silence(18))
        try #require(await eventually { transcripts == ["If the page loads,", "Stop."] })
        input.cancel()
    }

    @Test(arguments: [true, false])
    func onlyUnfinishedClausesSurviveBatchedOrSlowRecognition(batched: Bool) async throws {
        for (first, gap, expected) in [("Open Safari.", 25, "Stop."),
                                       ("What I didn’t say was...", 25, "What I didn’t say was... Stop."),
                                       ("The instructions say.", 25, "The instructions say. Stop."),
                                       ("If the page loads,", 44, "If the page loads, Stop."),
                                       ("If the page loads,", 45, "Stop.")] {
            let capture = ReplayCapture()
            // If the entire 900 ms pause was queued, the old utterance is
            // already stale and must not even be sent to the recognizer.
            let script = batched && gap == 45 ? ["Stop."] : [first, "Stop."]
            let engine = FakeEngine(script: script)
            await engine.configure(latency: .milliseconds(50))
            let input = SpeechInput(capture: capture, engine: engine)
            var transcripts = [String]()
            input.onTranscript = { transcripts.append($0) }
            input.start(continuous: true)
            defer { input.cancel() }
            capture.feed(signal() + silence(gap), notify: !batched)
            if !batched { try #require(await eventually { await engine.calls == 1 }) }
            capture.feed(signal() + silence(46))
            try #require(await eventually { transcripts == [expected] }, "\(first) gap=\(gap) heard=\(transcripts)")
            #expect(await engine.calls == script.count)
        }
    }

    @Test func completeQuestionsDeliverAtTheNormalEndpointAndDoNotAbsorbTheNextTurn() async throws {
        let requests = ["Scroll to the top and tell me what the fee is.", "Tell me which seats are available.",
                        "Read what the label says.", "What did the banner say?", "Stop listening."]
        let capture = ReplayCapture()
        let input = SpeechInput(capture: capture, engine: FakeEngine(script: requests))
        var heard = [String]()
        input.onTranscript = { heard.append($0) }
        input.start(continuous: true)
        defer { input.cancel() }
        for index in requests.indices {
            capture.feed(signal() + silence(18))
            try #require(await eventually { heard.count > index })
            #expect(heard[index] == requests[index])
        }
    }

    @Test func livePreviewWaitsForSilenceAndDecodesOnce() async throws {
        let capture = ReplayCapture(), engine = FakeEngine()
        let input = SpeechInput(capture: capture, engine: engine)
        var guesses = [String](), transcripts = [String]()
        input.onTentativeTranscript = { guesses.append($0) }
        input.onTranscript = { transcripts.append($0) }
        input.start(continuous: true)
        capture.feed(signal() + silence(7))
        try #require(await eventually { await engine.warm })
        #expect(await engine.calls == 0)
        capture.feed(silence(1))
        try #require(await eventually { guesses.count == 1 })
        capture.feed(silence(9))
        #expect(transcripts.isEmpty)
        capture.feed(silence(1))
        try #require(await eventually { transcripts == guesses })
        #expect(await engine.calls == 1)
        input.cancel()
    }

    @Test(arguments: [true, false])
    func resumedSpeechDiscardsSpeculation(notify: Bool) async throws {
        let capture = ReplayCapture(), engine = FakeEngine()
        await engine.configure(latency: .milliseconds(60))
        let input = SpeechInput(capture: capture, engine: engine)
        var guesses = [String](), transcripts = [String]()
        input.onTentativeTranscript = { guesses.append($0) }
        input.onTranscript = { transcripts.append($0) }
        input.start(continuous: true)
        capture.feed(signal() + silence(8))
        try #require(await eventually { await engine.calls == 1 })
        capture.feed(signal() + silence(8), notify: notify)
        try #require(await eventually { guesses == ["command 2"] })
        #expect(transcripts.isEmpty)
        capture.feed(silence(10))
        try #require(await eventually { transcripts == ["command 2"] })
        #expect(await engine.calls == 2)
        input.cancel()
    }

    @Test func tentativeFailureOnlyRetriesOnConfirmation() async throws {
        let capture = ReplayCapture(), engine = FakeEngine()
        await engine.configure(transcribeErrorOnce: true)
        let input = SpeechInput(capture: capture, engine: engine)
        var transcripts = [String]()
        input.onTranscript = { transcripts.append($0) }
        input.start(continuous: true)
        capture.feed(signal() + silence(8))
        try #require(await eventually { await engine.calls == 1 })
        capture.feed(silence(10))
        try #require(await eventually { transcripts == ["command 2"] })
        input.cancel()
    }

    @Test(arguments: [true, false])
    func holdPublishesOnlyJoinedSectionsAtRelease(retry: Bool) async throws {
        let capture = ReplayCapture(), engine = FakeEngine()
        await engine.configure(transcribeErrorOnce: retry)
        let input = SpeechInput(capture: capture, engine: engine)
        var transcripts = [String]()
        input.onTranscript = { transcripts.append($0) }
        input.start()
        capture.feed(signal() + silence(35 * 50 - 10))
        try #require(await eventually { await engine.warm })
        #expect(await engine.calls == 0)
        capture.feed([0])
        try #require(await eventually { await engine.calls == 1 })
        #expect(transcripts.isEmpty)
        input.finish()
        try #require(await eventually { input.status == .idle })
        #expect(transcripts == [retry ? "command 2" : "command 1 command 2"])
    }

    @Test(arguments: [false, true])
    func multipleSectionsPublishOnceAndNeverCrossARecordingBoundary(restart: Bool) async throws {
        let capture = ReplayCapture(), engine = FakeEngine()
        await engine.configure(latency: .milliseconds(30))
        let input = SpeechInput(capture: capture, engine: engine)
        var transcripts = [String]()
        input.onTranscript = { transcripts.append($0) }
        input.start()
        capture.feed(signal() + silence(66 * 50))
        try #require(await eventually { await engine.calls == 2 })
        #expect(transcripts.isEmpty)
        if restart {
            input.cancel()
            input.start()
        }
        capture.feed(signal(), notify: false)
        input.finish()
        try #require(await eventually { input.status == .idle })
        #expect(transcripts == [restart ? "command 3" : "command 1 command 2 command 3"])
        #expect(await engine.calls == 3)
    }

    @Test func sectionUsesFirstQuietestWindowWithoutDroppingAudio() {
        var detector = SpeechSegmenter(continuous: false)
        let audio = signal(31 * 50) + silence(10) + signal(4 * 50)
        audio.withUnsafeBufferPointer { detector.consume($0) { _ in } }
        let section = detector.takeSection() ?? []
        #expect(section.count == 31 * 16_000)
        let roundTrip = section + (detector.finish() ?? [])
        #expect(roundTrip == audio)
    }

    @Test func manualFinishIncludesLastUndeliveredSlice() async {
        let capture = ReplayCapture()
        let engine = FakeEngine()
        let input = SpeechInput(capture: capture, engine: engine)
        var transcripts: [String] = [], states: [SpeechInput.Status] = []
        var starts = 0
        var levels: [Float] = []
        input.onLevel = { levels.append($0) }
        input.onTranscript = { transcripts.append($0) }
        input.onSpeechStart = { _ in starts += 1 }
        input.onStatusChange = { states.append($0) }
        input.start()
        capture.feed(silence(20))
        capture.feed(signal())
        #expect(levels.count == 2 && levels.first == 0 && (levels.last ?? 0) > 0)
        capture.feed(signal(), notify: false)
        input.finish()
        #expect(levels.count == 2)
        #expect(!capture.running)
        #expect(input.status == .transcribing)
        #expect(await eventually { input.status == .idle })
        #expect(transcripts == ["command 1"])
        #expect(starts == 1)
        #expect(states == [.recording, .transcribing, .idle])
        #expect(!(await engine.warm))
    }

    @Test func meterUsesAudioClockAndCoalescesDrains() {
        let capture = ReplayCapture()
        let input = SpeechInput(capture: capture, engine: FakeEngine())
        var levels: [Float] = []
        input.onLevel = { levels.append($0) }
        input.start()
        for _ in 0..<50 { capture.feed(silence(1)) }
        #expect(levels == [Float](repeating: 0, count: 30))
        capture.feed(signal(1) + silence(49))
        #expect(levels.count == 31 && (levels.last ?? 0) > 0)
        input.cancel()
        capture.feed(signal())
        #expect(levels.count == 31)
    }

    @Test func noActivityWhileClosedOrSilent() async {
        let capture = ReplayCapture()
        let engine = FakeEngine()
        let input = SpeechInput(capture: capture, engine: engine)
        var starts = 0, transcripts = 0
        input.onSpeechStart = { _ in starts += 1 }
        input.onTranscript = { _ in transcripts += 1 }
        capture.feed(signal())
        input.start(continuous: true)
        capture.feed(silence(100))
        await Task.yield()
        #expect(!(await engine.loaded))
        #expect(!(await engine.warm))
        input.finish()
        #expect(await eventually { input.status == .idle })
        capture.feed(signal())
        #expect(starts == 0)
        #expect(transcripts == 0)
        #expect(await engine.calls == 0)
        #expect(!(await engine.loaded))
    }

    @Test(arguments: [true, false])
    func quietListeningKeepsOnlyCaptureAndReloadsOnVoice(pressure: Bool) async throws {
        let capture = ReplayCapture()
        let engine = FakeEngine()
        let input = SpeechInput(capture: capture, engine: engine, expiry: pressure ? .seconds(90) : .milliseconds(70))
        var transcripts = [String]()
        input.onTranscript = { transcripts.append($0) }
        input.start(continuous: true)
        capture.feed(signal())
        try #require(await eventually { await engine.warm })
        capture.feed(silence(18))
        try #require(await eventually { transcripts.count == 1 })
        if pressure { input.budget = .memoryPressure }
        try #require(await eventually { await engine.unloads == 1 })
        #expect(capture.running && input.status == .recording)
        #expect(!(await engine.loaded))
        capture.feed(signal())
        try #require(await eventually { await engine.loaded })
        capture.feed(silence(18))
        try #require(await eventually { transcripts.count == 2 })
        #expect(transcripts == ["command 1", "command 2"])
        input.cancel()
    }

    @Test(arguments: [true, false])
    func rapidRestartCarriesPressureUntilActuallyUnloaded(whileRecording: Bool) async throws {
        let engine = FakeEngine()
        let input = SpeechInput(capture: ReplayCapture(), engine: engine, expiry: .seconds(90))
        input.start()
        try #require(await eventually { await engine.warm })
        if whileRecording { input.budget = .memoryPressure }
        input.cancel()
        if !whileRecording { input.budget = .memoryPressure }
        input.start() // intentionally before the release job can run
        try #require(await eventually { await engine.loaded })
        input.cancel()
        try #require(await eventually { await engine.unloads == 1 })
        #expect(!(await engine.loaded))
    }

    @Test func memoryPressureSurvivesUnloadingAndStopsWarmingMidUtterance() async throws {
        let capture = ReplayCapture(), engine = FakeEngine()
        let input = SpeechInput(capture: capture, engine: engine)
        var guesses = 0, transcripts = [String]()
        input.onTentativeTranscript = { _ in guesses += 1 }
        input.onTranscript = { transcripts.append($0) }
        input.start(continuous: true)
        capture.feed(signal())
        try #require(await eventually { await engine.warm })
        input.budget = .memoryPressure
        #expect(await eventually { !(await engine.warm) })
        capture.feed(silence(18))
        try #require(await eventually { await engine.unloads == 1 })
        capture.feed(signal() + silence(12))
        try #require(await eventually { await engine.loaded })
        #expect(!(await engine.warm))
        capture.feed(silence(6))
        try #require(await eventually { transcripts.count == 2 })
        #expect(await eventually { await engine.unloads == 2 })
        #expect(guesses == 0)
        #expect(capture.running)
        input.budget = .normal
        capture.feed(signal() + silence(8))
        try #require(await eventually { guesses == 1 })
        capture.feed(silence(10))
        try #require(await eventually { transcripts.count == 3 })
        #expect(await engine.unloads == 2)
        input.cancel()
    }

    @Test(arguments: [SpeechInput.Budget.lowPower, .thermalLimit])
    func batterySaverWaitsOutShortPausesAndHeatDisablesEarlyWork(_ power: SpeechInput.Budget) async throws {
        let capture = ReplayCapture(), engine = FakeEngine()
        let input = SpeechInput(capture: capture, engine: engine)
        input.budget = power
        var guesses = [String](), transcripts = [String]()
        input.onTentativeTranscript = { guesses.append($0) }
        input.onTranscript = { transcripts.append($0) }
        input.start(continuous: true)
        capture.feed(signal() + silence(11))
        try #require(await eventually { await engine.loaded })
        #expect(await engine.calls == 0)
        #expect(!(await engine.warm))
        // A brief pause inside the sentence should not cost an extra pass.
        capture.feed(signal() + silence(12))
        if power == .lowPower {
            try #require(await eventually { guesses == ["command 1"] })
        } else { #expect(guesses.isEmpty) }
        #expect(transcripts.isEmpty)
        capture.feed(silence(6))
        try #require(await eventually { transcripts == ["command 1"] })
        #expect(await engine.calls == 1)
        #expect(guesses.count == (power == .lowPower ? 1 : 0))
        input.cancel()
    }

    @Test func conservingPowerSkipsPeriodicGPUWorkButNotRecognition() async throws {
        let capture = ReplayCapture(), engine = FakeEngine()
        let input = SpeechInput(capture: capture, engine: engine)
        input.budget = .lowPower
        input.start()
        capture.feed(signal())
        try #require(await eventually { await engine.loaded })
        #expect(!(await engine.warm))
        input.finish()
        try #require(await eventually { input.status == .idle })
        #expect(await engine.calls == 1)
    }

    @Test(arguments: [true, false])
    func speechDuringPreviousInferenceSupersedesPendingCommand(notify: Bool) async {
        let capture = ReplayCapture()
        let engine = FakeEngine()
        await engine.configure(latency: .milliseconds(120))
        let input = SpeechInput(capture: capture, engine: engine)
        var transcripts: [String] = []
        var starts = 0
        input.onTranscript = { transcripts.append($0) }
        input.onSpeechStart = { _ in starts += 1 }
        input.start(continuous: true)
        capture.feed(signal())
        #expect(await eventually { await engine.warm })
        capture.feed(silence(18))
        #expect(await eventually { await engine.calls == 1 })
        capture.feed(signal(), notify: notify)
        #expect(await eventually { starts == 2 })
        #expect(transcripts.isEmpty)
        #expect(capture.running)
        capture.feed(silence(18))
        #expect(await eventually { transcripts.count == 1 })
        #expect(transcripts == ["command 2"])
        #expect(!(await engine.warm))
        #expect(input.status == .recording)
        input.finish()
        #expect(await eventually { input.status == .idle })
        #expect(await engine.calls == 2)
    }

    @Test func cancelWhileTranscribingAndRestart() async {
        let capture = ReplayCapture()
        let engine = FakeEngine()
        await engine.configure(latency: .milliseconds(120))
        let input = SpeechInput(capture: capture, engine: engine)
        var transcripts: [String] = []
        input.onTranscript = { transcripts.append($0) }
        input.start()
        capture.feed(signal())
        input.finish()
        #expect(await eventually { await engine.calls == 1 })
        input.cancel()
        #expect(!capture.running)
        #expect(input.status == .idle)
        input.start()
        capture.feed(signal())
        input.finish()
        #expect(await eventually { input.status == .idle })
        #expect(transcripts == ["command 2"])
        #expect(!(await engine.warm))
    }

    @Test(arguments: [true, false])
    func supersededTranscriptionFailureDoesNotCancelCorrection(notify: Bool) async {
        let capture = ReplayCapture()
        let engine = FakeEngine()
        await engine.configure(latency: .milliseconds(120), transcribeErrorOnce: true)
        let input = SpeechInput(capture: capture, engine: engine)
        var transcripts: [String] = []
        var errors = 0
        input.onTranscript = { transcripts.append($0) }
        input.onError = { _ in errors += 1 }
        input.start(continuous: true)
        capture.feed(signal() + silence(18))
        #expect(await eventually { await engine.calls == 1 })
        capture.feed(signal() + silence(18), notify: notify)
        #expect(await eventually { transcripts.count == 1 })
        #expect(transcripts == ["command 2"])
        #expect(errors == 0)
        #expect(capture.running)
        input.cancel()
    }

    @Test func pendingCaptureFailureDiscardsCompletedLiveCommand() async {
        let capture = ReplayCapture()
        let engine = FakeEngine()
        await engine.configure(latency: .milliseconds(120))
        let input = SpeechInput(capture: capture, engine: engine)
        var errors: [String] = []
        var transcripts: [String] = []
        input.onError = { errors.append($0.localizedDescription) }
        input.onTranscript = { transcripts.append($0) }
        input.start(continuous: true)
        capture.feed(signal() + silence(18))
        #expect(await eventually { await engine.calls == 1 })
        capture.drainError = SpeechError.inputChanged
        #expect(await eventually { input.status == .idle })
        #expect(errors == [SpeechError.inputChanged.localizedDescription])
        #expect(transcripts.isEmpty)
        #expect(!capture.running)
    }

    @Test func expiredHoldDiscardsThePartialCommandAndClosesCapture() async {
        let capture = ReplayCapture()
        let engine = FakeEngine()
        let input = SpeechInput(capture: capture, engine: engine, recordingLimit: .milliseconds(50))
        var errors = [String]()
        input.onTranscript = { _ in Issue.record("An expired recording is not an instruction.") }
        input.onError = { errors.append($0.localizedDescription) }
        input.start()
        capture.feed(signal())
        #expect(await eventually { input.status == .idle })
        input.finish()
        #expect(!capture.running)
        #expect(errors == [SpeechError.utteranceTooLong.localizedDescription])
        #expect(await engine.calls == 0)
    }

    @Test func overlongContinuousUtteranceDoesNotRunAnyPartAndCanRestart() async {
        let capture = ReplayCapture()
        let engine = FakeEngine()
        let input = SpeechInput(capture: capture, engine: engine)
        var transcripts: [String] = []
        var errors: [String] = []
        input.onTranscript = { transcripts.append($0) }
        input.onError = { errors.append($0.localizedDescription) }
        input.start(continuous: true)
        // Continuous strong speech reaches the cap and continues without a pause.
        // Supply irregular short slices rather than a single oversized callback.
        let voiced = signal(25)
        for _ in 0..<62 { capture.feed(voiced) }
        capture.feed(silence(18))
        #expect(input.status == .idle)
        #expect(!capture.running)
        #expect(errors == [SpeechError.utteranceTooLong.localizedDescription])
        #expect(transcripts.isEmpty)
        #expect(await engine.calls == 0)
        input.start(continuous: true)
        capture.feed(signal() + silence(18))
        #expect(await eventually { transcripts.count == 1 })
        #expect(transcripts == ["command 1"])
        input.cancel()
    }

    @Test func delayedLoadCannotWarmCancelledSession() async {
        let capture = ReplayCapture()
        let engine = FakeEngine()
        await engine.configure(load: .milliseconds(80))
        let input = SpeechInput(capture: capture, engine: engine, expiry: .milliseconds(50))
        input.start()
        #expect(await eventually { await engine.loading })
        input.cancel()
        #expect(await eventually { await engine.unloads == 1 })
        #expect(!(await engine.warm))
        #expect(!(await engine.loaded))
    }

    @Test func idleExpirySlidesWithEachSession() async throws {
        let capture = ReplayCapture()
        let engine = FakeEngine()
        let input = SpeechInput(capture: capture, engine: engine, expiry: .milliseconds(160))
        input.start()
        #expect(await eventually { await engine.warm })
        input.cancel()
        try await Task.sleep(for: .milliseconds(90))
        input.start()
        #expect(await eventually { await engine.warm })
        try await Task.sleep(for: .milliseconds(90))
        #expect(await engine.unloads == 0)
        input.cancel()
        #expect(await eventually { await engine.unloads == 1 })
        #expect(!(await engine.loaded))
        input.start()
        #expect(await eventually { await engine.warm })
        input.cancel()
    }

    @Test func failedLoadClosesMicrophone() async {
        let capture = ReplayCapture()
        let engine = FakeEngine()
        await engine.configure(error: SpeechError.noInputDevice)
        let input = SpeechInput(capture: capture, engine: engine)
        var errors = 0
        input.onError = { _ in errors += 1 }
        input.start()
        #expect(await eventually { input.status == .idle })
        #expect(!capture.running)
        #expect(errors == 1)
    }

    @Test func routeChangeStopsCaptureAndAllowsRestart() async {
        let capture = ReplayCapture()
        let engine = FakeEngine()
        let input = SpeechInput(capture: capture, engine: engine)
        var errors = 0
        input.onError = { _ in errors += 1 }
        input.start(continuous: true)
        capture.drainError = SpeechError.inputChanged
        capture.onAvailable?()
        #expect(input.status == .idle)
        #expect(!capture.running)
        #expect(errors == 1)
        capture.drainError = nil
        input.start()
        capture.feed(signal())
        input.finish()
        #expect(await eventually { input.status == .idle })
        #expect(await engine.calls == 1)
    }

    @Test func routeChangeDiscoveredAtReleaseDiscardsPartialCommand() async {
        let capture = ReplayCapture()
        let engine = FakeEngine()
        let input = SpeechInput(capture: capture, engine: engine)
        var errors: [String] = []
        var transcripts: [String] = []
        input.onError = { errors.append($0.localizedDescription) }
        input.onTranscript = { transcripts.append($0) }
        input.start()
        capture.feed(signal())
        // The route changed, but release happened ahead of onAvailable.
        capture.drainError = SpeechError.inputChanged
        input.finish()
        #expect(input.status == .idle)
        #expect(!capture.running)
        #expect(errors == [SpeechError.inputChanged.localizedDescription])
        capture.drainError = nil
        input.start()
        capture.feed(signal())
        input.finish()
        #expect(await eventually { input.status == .idle })
        #expect(transcripts == ["command 1"])
        #expect(await engine.calls == 1)
    }

    @Test func cancellationFromOnsetDiscardsQueuedUtterance() async {
        let capture = ReplayCapture()
        let engine = FakeEngine()
        let input = SpeechInput(capture: capture, engine: engine)
        input.onSpeechStart = { [weak input] _ in input?.cancel() }
        input.start(continuous: true)
        capture.feed(signal() + silence(18))
        #expect(input.status == .idle)
        #expect(!capture.running)
        #expect(await engine.calls == 0)
    }

    @Test func rapidCancellationIsNotAQueueOfLoads() async {
        let capture = ReplayCapture()
        let engine = FakeEngine()
        let input = SpeechInput(capture: capture, engine: engine, expiry: .milliseconds(50))
        for _ in 0..<50 {
            input.start()
            input.cancel()
        }
        #expect(await eventually { await engine.unloads == 1 })
        #expect(!(await engine.warm))
        #expect(!capture.running)
    }

    @Test func finishFromOnsetPreservesAlreadySegmentedCommand() async {
        let capture = ReplayCapture()
        let engine = FakeEngine()
        let input = SpeechInput(capture: capture, engine: engine)
        var transcript: String?
        input.onSpeechStart = { [weak input] _ in input?.finish() }
        input.onTranscript = { transcript = $0 }
        input.start(continuous: true)
        capture.feed(signal() + silence(20))
        #expect(await eventually { input.status == .idle })
        #expect(transcript == "command 1")
        #expect(await engine.calls == 1)
    }

    @Test func primeDoesNotRetainWeightsOrOpenCapture() async throws {
        let capture = ReplayCapture()
        let engine = FakeEngine()
        let input = SpeechInput(capture: capture, engine: engine)
        try await input.prepareSpeechModel()
        #expect(await engine.unloads == 1)
        #expect(!(await engine.loaded))
        #expect(!(await engine.warm))
        #expect(!capture.running)
        try await input.prepareSpeechModel()
        #expect(await engine.unloads == 1)
        input.start()
        #expect(await eventually { await engine.warm })
        input.cancel()
    }

    @Test func startDuringPrimeRetainsLoadedModelForSession() async throws {
        let capture = ReplayCapture()
        let engine = FakeEngine()
        await engine.configure(load: .milliseconds(80))
        let input = SpeechInput(capture: capture, engine: engine)
        let priming = Task { try await input.prepareSpeechModel() }
        #expect(await eventually { await engine.loading })
        input.start()
        capture.feed(signal())
        try await priming.value
        #expect(await eventually { await engine.warm })
        #expect(await engine.unloads == 0)
        input.cancel()
    }

    @Test func primeErrorDuringStartCanRetryWithoutStaleError() async throws {
        let capture = ReplayCapture()
        let engine = FakeEngine()
        await engine.configure(load: .milliseconds(60), error: SpeechError.noInputDevice, failOnce: true)
        let input = SpeechInput(capture: capture, engine: engine)
        var errors = 0
        input.onError = { _ in errors += 1 }
        let priming = Task { try await input.prepareSpeechModel() }
        #expect(await eventually { await engine.loading })
        input.start()
        try await priming.value
        #expect(await eventually { await engine.warm })
        #expect(capture.running)
        #expect(errors == 0)
        #expect(await engine.unloads == 1)
        capture.feed(signal())
        input.finish()
        #expect(await eventually { input.status == .idle })
    }

    @Test func primeAndRecordingLoadFailureReportsOnlySessionError() async throws {
        let capture = ReplayCapture()
        let engine = FakeEngine()
        await engine.configure(load: .milliseconds(60), error: SpeechError.noInputDevice)
        let input = SpeechInput(capture: capture, engine: engine)
        var errors = 0
        input.onError = { _ in errors += 1 }
        let priming = Task { try await input.prepareSpeechModel() }
        #expect(await eventually { await engine.loading })
        input.start()
        try await priming.value
        #expect(await eventually { input.status == .idle })
        #expect(errors == 1)
        #expect(!capture.running)
        #expect(!(await engine.warm))
        #expect(!(await engine.loaded))
    }

    @Test func firstFrameSeparatesAQuietAttackFromAContinuousTone() {
        for ramp in [true, false] {
            var detector = SpeechSegmenter(continuous: true)
            let samples = (0..<(10 * 320)).map { i in
                let envelope: Float = ramp ? 0.008 * min(1, Float(i) / 320) : 0.018
                return envelope * sin(Float(i) * 0.21)
            }
            var starts = [Duration]()
            (samples + silence(18)).withUnsafeBufferPointer { buffer in
                detector.consume(buffer) {
                    if case .onset(let time, _) = $0 { starts.append(time) }
                }
            }
            #expect(starts == (ramp ? [.zero] : []))
        }
    }

    @Test(arguments: [Float(0.001), 0.00155])
    func aQuietLeadInIsKeptEvenWhenTheVerbIsMuchLouder(level: Float) {
        // A faint “do not” can precede a louder movement by more than
        // the pre-roll. It must own the onset, not disappear from the text.
        let lead = (0..<(12 * 320)).map { level * sin(Float($0) * 0.21) }
        let phrase = lead + silence(14) + signal()
        // The quiet lead straddles the ring boundary. A second command
        // immediately after a complete pause must not inherit its audio.
        var detector = SpeechSegmenter(continuous: true)
        var clips = [[Float]](), starts = [Duration]()
        for audio in [silence(35) + phrase + silence(18), signal() + silence(18)] {
            audio.withUnsafeBufferPointer { buffer in
                detector.consume(buffer) {
                    if case .utterance(let clip) = $0 { clips.append(clip) }
                    if case .onset(let time, _) = $0 { starts.append(time) }
                }
            }
            detector.acceptBoundary()
        }
        #expect(starts == [.milliseconds(700), .milliseconds(1780)])
        #expect(clips.count == 2)
        let expected = phrase + silence(8)
        #expect(clips.first?.suffix(expected.count).elementsEqual(expected) == true)
        #expect(clips.last?.elementsEqual(signal() + silence(8)) == true)
    }

    @Test func quietLeadCannotReachAcrossAFullPause() {
        let faint = (0..<(12 * 320)).map { 0.001 * sin(Float($0) * 0.21) }
        let audio = silence(24) + faint + silence(18) + signal() + silence(18)
        var detector = SpeechSegmenter(continuous: true)
        var starts = [Duration](), clips = [[Float]]()
        audio.withUnsafeBufferPointer { buffer in
            detector.consume(buffer) {
                if case .utterance(let clip) = $0 { clips.append(clip) }
                if case .onset(let time, _) = $0 { starts.append(time) }
            }
        }
        #expect(starts == [.milliseconds(1080)])
        #expect(clips.count == 1)
        #expect(clips.first?.elementsEqual(silence(10) + signal() + silence(8)) == true)
    }

    @Test(arguments: [Float(0.05), 0.08, 0.11])
    func separateCommandsOverRoomRumble(bandwidth: Float) {
        // The device can deliver digital silence before its real noise floor.
        // Vary a low-frequency background, including between the two commands.
        var detector = SpeechSegmenter(continuous: true)
        var seed: UInt32 = 731, a: Float = 0, b: Float = 0, c: Float = 0
        let first = signal(16, level: 0.05)
        let second = signal(10, level: 0.015)
        let speech = silence(40) + first + silence(36) + second + silence(60)
        var starts = 0, ends = [Int]()
        for i in 0..<(speech.count / 320) {
            let input = speech[(i * 320)..<(i * 320 + 320)].map { sample in
                seed = 1664525 &* seed &+ 1013904223
                let white = Float(seed) / Float(UInt32.max) - 0.5
                a += bandwidth * (white - a)
                b += bandwidth * (a - b)
                c += bandwidth * (b - c)
                let gain: Float = i < 6 ? 0 : (i % 23 < 3 ? 0.023 : 0.014)
                return sample + gain * (c + 0.009 * white) / sqrt(bandwidth)
            }
            input.withUnsafeBufferPointer { frame in
                detector.consume(frame) { event in
                    switch event {
                    case .onset: starts += 1
                    case .utterance: ends.append(i)
                    case .tooLong: Issue.record("Room noise held capture open")
                    }
                }
            }
        }
        #expect(starts == 2)
        #expect(ends.count == 2)
        #expect(ends.first.map { (73...82).contains($0) } == true)
        #expect(ends.last.map { (119...128).contains($0) } == true)
        #expect(detector.finish() == nil)
    }

    @Test(arguments: [Float(90), 165, 210, 235])
    func changingBassCannotStartOrExtendACommand(hertz: Float) {
        // A motor can become louder than the voice after a silent device
        // start. It must neither interrupt nor hold the next command open.
        let speech = silence(50) + signal(12, level: 0.015) + silence(50)
        let samples = speech.enumerated().map { i, sample in
            let t = Float(i) / Float(SpeechSegmenter.sampleRate)
            let ramp = min(1, max(0, (t - 0.2) * 12))
            let gain = ramp * (0.02 + 0.018 * sin(13 * t))
            return sample + gain * sin(2 * .pi * hertz * t)
        }
        var detector = SpeechSegmenter(continuous: true)
        var starts = [Duration](), segments = [[Float]]()
        samples.withUnsafeBufferPointer { buffer in
            detector.consume(buffer) {
                switch $0 {
                case .onset(let offset, _): starts.append(offset)
                case .utterance(let audio): segments.append(audio)
                case .tooLong: Issue.record("Room noise held capture open")
                }
            }
        }
        #expect(starts == [.seconds(1)])
        #expect(segments.count == 1)
        #expect(detector.finish() == nil)
    }

    @Test(arguments: [Float(0.18), 1.3])
    func softSpeechBridgesTwoShortPausesButCannotStartSpeech(frequency: Float) {
        // A quiet vowel or sibilant separates two 160 ms gaps. Neither
        // gap is a complete pause, even below the onset threshold.
        let soft = (0..<(5 * 320)).map { 0.001 * sin(Float($0) * frequency) }
        var segmenter = SpeechSegmenter(continuous: true)
        var starts = 0, ends = 0
        func feed(_ samples: [Float]) {
            samples.withUnsafeBufferPointer { buffer in
                segmenter.consume(buffer) {
                    switch $0 {
                    case .onset: starts += 1
                    case .utterance: ends += 1
                    case .tooLong: Issue.record("Unexpected long utterance")
                    }
                }
            }
        }
        feed(soft + silence(25))
        #expect(starts == 0)
        feed(signal() + silence(8) + soft + silence(8))
        #expect(starts == 1)
        #expect(ends == 0)
        feed(signal() + silence(20))
        #expect(starts == 1)
        #expect(ends == 1)
    }

    @Test func suddenBroadbandNoiseDoesNotTriggerButQuietSpeechDoes() {
        var segmenter = SpeechSegmenter(continuous: true)
        var state: UInt32 = 3
        func noise(_ frames: Int, gain: Float) -> [Float] {
            (0..<(frames * 320)).map { _ in
                state = 1664525 &* state &+ 1013904223
                return (Float(state) / Float(UInt32.max) - 0.5) * 2 * gain
            }
        }
        var starts = 0
        var utterances = 0
        func emit(_ event: SpeechSegmenter.Event) {
            switch event {
            case .onset: starts += 1
            case .utterance: utterances += 1
            case .tooLong: Issue.record("Unexpected long utterance")
            }
        }
        // A sudden 22dB background jump should adapt without calling onSpeechStart.
        (noise(30, gain: 0.001) + noise(60, gain: 0.013)).withUnsafeBufferPointer { segmenter.consume($0, emit: emit) }
        #expect(starts == 0)
        let command = zip(signal(level: 0.018), noise(10, gain: 0.013)).map(+)
        (command + noise(20, gain: 0.013)).withUnsafeBufferPointer { segmenter.consume($0, emit: emit) }
        #expect(starts == 1)
        #expect(utterances == 1)
    }

    @Test func risingFricativeSignalsBeforeVowel() {
        var segmenter = SpeechSegmenter(continuous: true)
        var state: UInt32 = 7
        var previous: Float = 0
        var onsets = 0
        func emit(_ event: SpeechSegmenter.Event) {
            if case .onset = event { onsets += 1 }
        }
        silence(10).withUnsafeBufferPointer { segmenter.consume($0, emit: emit) }
        for gain: Float in [0.015, 0.035] {
            let fricative = (0..<320).map { _ -> Float in
                state = 1664525 &* state &+ 1013904223
                let white = (Float(state) / Float(UInt32.max) - 0.5) * 2
                defer { previous = white }
                return (white - previous) * gain
            }
            fricative.withUnsafeBufferPointer { segmenter.consume($0, emit: emit) }
        }
        #expect(onsets == 1)
    }

    @Test(arguments: [Float(0), 3, 6, 10])
    func broadbandNoiseDoesNotJoinAdjacentCommands(pulsesPerSecond: Float) {
        var segmenter = SpeechSegmenter(continuous: true)
        var state: UInt32 = 42
        var onsets = 0, utterances = 0
        func emit(_ event: SpeechSegmenter.Event) {
            switch event {
            case .onset: onsets += 1
            case .utterance: utterances += 1
            case .tooLong: Issue.record("Unexpected long utterance")
            }
        }
        // A loud step or a quieter cycling fan starts at the end of the
        // first word. Its peaks must not keep resetting the pause timer.
        let pause = pulsesPerSecond == 0 ? 65 : 45
        let word = signal()
        var elapsed = 0
        for turn in 1...2 {
            var audio = word + silence(pause)
            for i in (turn == 1 ? word.count : 0)..<audio.count {
                state = 1664525 &* state &+ 1013904223
                let t = Float(elapsed) / Float(SpeechSegmenter.sampleRate)
                let gain = pulsesPerSecond == 0 ? 0.08 : 0.003 * (1 + 0.4 * sin(2 * .pi * pulsesPerSecond * t))
                audio[i] += (Float(state) / Float(UInt32.max) - 0.5) * gain
                elapsed += 1
            }
            audio.withUnsafeBufferPointer { segmenter.consume($0, emit: emit) }
            #expect(onsets == turn)
            #expect(utterances == turn)
        }
        let stillActive = segmenter.finish() != nil
        #expect(!stillActive)
    }

    @Test func segmenterPrerollPauseAndManualMode() {
        var segmenter = SpeechSegmenter(continuous: true)
        var onsets = 0
        var utterances: [[Float]] = []
        let command = signal()
        let lead = silence(9)
        let payload = lead + command + silence(17)
        func emit(_ event: SpeechSegmenter.Event) {
            switch event {
            case .onset: onsets += 1
            case .utterance(let x): utterances.append(x)
            case .tooLong: Issue.record("Unexpected long utterance")
            }
        }
        // A deliberately irregular callback size must not change sample-clock thresholds.
        for i in stride(from: 0, to: payload.count, by: 137) {
            Array(payload[i..<min(i + 137, payload.count)]).withUnsafeBufferPointer { segmenter.consume($0, emit: emit) }
        }
        #expect(onsets == 1)
        #expect(utterances.isEmpty)
        silence(1).withUnsafeBufferPointer { segmenter.consume($0, emit: emit) }
        #expect(utterances.count == 1)
        let exactPreroll = utterances.first == lead + command + silence(8)
        #expect(exactPreroll)
        #expect(segmenter.finish() == nil)

        var manual = SpeechSegmenter(continuous: false)
        (lead + command + silence(30) + command).withUnsafeBufferPointer { manual.consume($0, emit: emit) }
        #expect(utterances.count == 1)
        let manualExact = manual.finish() == lead + command + silence(30) + command
        #expect(manualExact)
    }

    @Test func quietAdaptiveNoiseDoesNotTrigger() {
        var segmenter = SpeechSegmenter(continuous: true)
        var state: UInt32 = 123
        let frames = 100
        let ambient: [Float] = (0..<(frames * 320)).map { i in
            state = 1664525 &* state &+ 1013904223
            return (Float(state) / Float(UInt32.max) - 0.5) * (0.012 + Float(i) * 0.0000003)
        }
        var onsets = 0, utterances = 0
        func emit(_ event: SpeechSegmenter.Event) {
            switch event {
            case .onset: onsets += 1
            case .utterance: utterances += 1
            case .tooLong: Issue.record("Unexpected long utterance")
            }
        }
        ambient.withUnsafeBufferPointer { segmenter.consume($0, emit: emit) }
        #expect(onsets == 0)
        (signal() + silence(18)).withUnsafeBufferPointer { segmenter.consume($0, emit: emit) }
        #expect(onsets == 1)
        #expect(utterances == 1)
    }
}
