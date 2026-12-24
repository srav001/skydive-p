import Accelerate
import CohereMetal
import Foundation
import SkydiveCore

/// Local command transcription. All events are delivered on the main actor. No microphone, network,
/// clipboard, hotkey or UI work happens until the owning app explicitly starts a session.
@MainActor
public final class SpeechInput {
    public enum Status: Equatable, Sendable {
        case idle, recording, transcribing
    }

    public private(set) var status: Status = .idle

    /// Peak 20 ms RMS amplitude, normalized to 0...1. Driven only by incoming audio.
    public var onLevel: ((Float) -> Void)?
    public var onStatusChange: ((Status) -> Void)?
    /// A guess for local precomputation only. Never execute, display or persist it.
    /// Only onTranscript confirms a command; guesses can change or disappear.
    public var onTentativeTranscript: ((String) -> Void)?
    public var onTranscript: ((String) -> Void)?
    package var onUncertainMovement: ((LiveVoice.Question) -> Void)?
    public var onSpeechStart: ((ContinuousClock.Instant) -> Void)?
    public var onError: ((Error) -> Void)?

    private let capture: any SpeechCapture
    private let engine: any SpeechEngine
    private let modelFolder: URL?
    private let expiry: Duration
    package enum Budget: Sendable {
        case normal, lowPower, thermalLimit, memoryPressure
        package var allowsLiveWork: Bool { self == .normal || self == .lowPower }
    }
    // Only macOS can clear a resource constraint. An unloaded model is not
    // evidence that a memory warning has ended.
    package var budget: Budget = .normal {
        didSet {
            guard budget != oldValue, budget != .normal else { return }
            enqueue { [engine] in await engine.stopWarm() }
            releaseIfIdle()
        }
    }
    private let recordingLimit: Duration
    private var segmenter: SpeechSegmenter?
    private var captureRequested = ContinuousClock.now
    private var continuous = false
    private var generation = 0
    private var onsetID = 0
    private var speechActive = false
    /// Only the current, at most 30-second phrase owns audio. A preceding
    /// clause may affect parsing, but only the last onset can submit it.
    private var phraseStart = 0
    private var pendingAudio = [Int: [Float]]()
    private enum Reading: Sendable {
        case words(String)
        case unclear(LiveVoice.Question)
    }
    private var prediction: (count: Int, reading: Reading?)?
    private var fragment: (onset: Int, text: String)?
    private var sections: [String] = []
    private var retrySection: [Float]?
    private var sectionBusy = false
    private var modelPrimed = false
    private var engineQueue: Task<Void, Never>?
    private var deadline: DelayedAction?

    public convenience init() {
        let folder = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: ".cache/cohere-metal/nano-q8q4", directoryHint: .isDirectory)
        self.init(capture: AudioRecorder(), engine: NanoEngine(folder: folder), modelFolder: folder)
    }

    init(capture: any SpeechCapture, engine: any SpeechEngine, modelFolder: URL? = nil,
         expiry: Duration = .seconds(120), recordingLimit: Duration = .seconds(600)) {
        self.capture = capture
        self.engine = engine
        self.modelFolder = modelFolder
        self.expiry = expiry
        self.recordingLimit = recordingLimit
        capture.onAvailable = { [weak self] in self?.audioAvailable() }
    }

    deinit {
        let engine = engine
        let previous = engineQueue
        Task {
            await previous?.value
            await engine.unload()
        }
    }

    /// Prepare the AUHAL device without opening it. Call after the app has obtained Microphone permission.
    public func prepare() throws {
        try checkModel()
        try capture.prepare()
    }

    package var installed: Bool {
        guard let modelFolder else { return true }
        return FileManager.default.isReadableFile(atPath: modelFolder.appending(path: "weights.bin").path)
    }

    /// Exercise the packaged Metal pipeline in the command-line self-check.
    /// This separate input never configures a microphone or a warm-up timer.
    package static func transcribeFixture(_ file: URL) async throws -> String {
        let input = SpeechInput()
        try input.checkModel()
        return try await input.engine.transcribe(AudioLoader.load16kMono(url: file))
    }

    /// Compile the process-cached Metal kernels and immediately release the model weights.
    /// Optional: call once during onboarding/configuration to avoid a cold first command.
    /// This never opens the microphone and never starts periodic GPU warm-up. If a recording
    /// begins during preparation, its session takes ownership of the already-loading model.
    public func prepareSpeechModel() async throws {
        guard status == .idle, !modelPrimed else { return }
        try checkModel()
        let id = generation
        let previous = engineQueue
        let preparation = Task { [weak self, engine] in
            await previous?.value
            guard self?.generation == id, self?.status == .idle, self?.modelPrimed == false else { return }
            do {
                try await engine.load()
            } catch {
                await engine.unload()
                // A recording beginning during preparation owns the retry and any reported error;
                // do not let this now-stale setup error overwrite the active session's UI.
                guard self?.generation == id, self?.status == .idle else { return }
                throw error
            }
            self?.modelPrimed = true
            if self?.generation == id, self?.status == .idle {
                await engine.unload()
            }
        }
        engineQueue = Task { _ = try? await preparation.value }
        try await preparation.value
    }

    /// Tap-to-start mode records until finish(). Continuous mode recognizes on a pause, retaining the
    /// open microphone between commands so onSpeechStart can interrupt another operation independently.
    public func start(continuous: Bool = false) {
        guard status == .idle else { return }
        do {
            try checkModel()
            captureRequested = .now
            try capture.start()
        } catch {
            onError?(error)
            return
        }
        generation += 1
        let id = generation
        segmenter = SpeechSegmenter(continuous: continuous)
        self.continuous = continuous
        speechActive = false
        deadline = nil
        if !continuous {
            // Bound manual recordings even when a release never arrives. Continuous mode caps individual utterances.
            deadline = DelayedAction(after: recordingLimit) { [weak self] in
                guard let self, self.generation == id, self.status == .recording else { return }
                // A missing key-up or an unfinished instruction is not a submit.
                self.fail(SpeechError.utteranceTooLong, generation: id)
            }
        }
        if continuous {
            // An open live microphone is not itself a reason to load or
            // retain the recognizer. Start loading on voiced onset.
            if modelPrimed { scheduleRelease() }
        } else { load(generation: id) }
        setStatus(.recording)
    }

    private func load(generation id: Int, onset: Int? = nil) {
        enqueue { [weak self, engine] in
            guard self?.generation == id, onset == nil || onset == self?.onsetID else { return }
            do {
                try await engine.load()
                self?.modelPrimed = true
                guard let self, self.generation == id, self.status == .recording, self.budget == .normal,
                      onset == nil || onset == self.onsetID && self.speechActive else { return }
                await engine.startWarm()
            } catch {
                if onset == nil || onset == self?.onsetID { self?.fail(error, generation: id) }
            }
        }
    }

    /// Stop capturing immediately; deliver only the latest uninterrupted utterance.
    public func finish() {
        guard status == .recording else { return }
        let id = generation
        deadline = nil
        capture.stop()
        setStatus(.transcribing)
        guard generation == id, status == .transcribing else { return }
        do {
            let events = try drainAudio()
            handle(events, generation: id)
        } catch {
            fail(error, generation: id)
            return
        }
        guard generation == id, status == .transcribing else { return }
        let final = segmenter?.finish()
        segmenter = nil
        speechActive = false
        // Slack after the most recent sound is not a separate command.
        enqueueTranscription(final, generation: id, endsSession: true)
    }

    /// Close the microphone now and suppress all undelivered transcripts, including in-flight GPU results.
    public func cancel() {
        guard status != .idle else { return }
        generation += 1
        capture.stop()
        pendingAudio.removeAll()
        prediction = nil
        fragment = nil
        sections = []
        retrySection = nil
        sectionBusy = false
        segmenter = nil
        speechActive = false
        enqueue { [engine] in await engine.stopWarm() }
        enterIdle()
    }

    private func checkModel() throws {
        if let modelFolder, !installed {
            throw SpeechError.modelUnavailable(modelFolder)
        }
    }

    private func audioAvailable() {
        guard status == .recording else { return }
        let id = generation
        do {
            handle(try drainAudio(), generation: id)
            if generation == id, status == .recording, let level = segmenter?.takeLevel() {
                onLevel?(level)
            }
        } catch {
            fail(error, generation: id)
        }
    }

    private func drainAudio() throws -> [SpeechSegmenter.Event] {
        var events: [SpeechSegmenter.Event] = []
        try capture.drain { input in
            segmenter?.consume(input) { events.append($0) }
        }
        return events
    }

    private func handle(_ events: [SpeechSegmenter.Event], generation id: Int) {
        for event in events {
            guard generation == id, status != .idle else { return }
            switch event {
            case .onset(_, let adjoining):
                speechActive = true
                onsetID += 1
                if continuous {
                    deadline = nil
                    prediction = nil
                    if !adjoining {
                        phraseStart = onsetID
                        pendingAudio.removeAll()
                        fragment = nil
                    }
                    load(generation: id, onset: onsetID)
                }
            case .utterance(let samples):
                speechActive = false
                enqueueTranscription(samples, generation: id)
            case .tooLong:
                fail(SpeechError.utteranceTooLong, generation: id)
                return
            }
        }
        if speechActive, status == .recording {
            if continuous { predict(generation: id) }
            else { advanceRecording(generation: id) }
        }
        // Commit every queued event before calling app code. A callback may finish or cancel
        // synchronously, even when the same audio slice already contains a complete utterance.
        for case .onset(let offset, _) in events {
            guard generation == id, status != .idle else { return }
            // Without a device clock use the earlier start request, never
            // a later delivery time that could turn queued speech into consent.
            onSpeechStart?((capture.firstSampleTime ?? captureRequested) + offset)
        }
        if let fragment, fragment.onset == onsetID, status == .transcribing || segmenter?.canContinue == false {
            self.fragment = nil
            onTranscript?(fragment.text)
        }
    }

    /// On short, faint turns the encoder's frame alignment can invert a
    /// direction. Recheck only potential movements with fixed quiet context.
    /// Never execute an alternate transcript or apply this to dictation.
    private nonisolated static func readLive(_ audio: [Float], with engine: any SpeechEngine) async throws -> Reading {
        let text = try await engine.transcribe(audio).trimmed
        guard audio.count <= SpeechSegmenter.sampleRate * 3 / 2,
              vDSP.maximumMagnitude(audio) < NanoEngine.quietPeak,
              let movement = LiveVoice.movement(text) else { return .words(text) }
        let quiet = [Float](repeating: 0, count: NanoEngine.context)
        let alternate = try await engine.transcribe(quiet + audio + quiet)
        guard LiveVoice.movement(alternate)?.action == movement.action else { return .unclear(movement.question) }
        return .words(text)
    }

    /// The retained prefix is fixed before the endpoint. The serial queue
    /// lets confirmation use an in-flight pass without blocking capture or polling.
    private func predict(generation id: Int) {
        let count = segmenter?.tentativeCount(lowPower: budget == .lowPower)
        guard count != prediction?.count else { return }
        prediction = nil
        guard let count, budget.allowsLiveWork else { return }
        let onset = onsetID
        prediction = (count, nil)
        enqueue { [weak self, engine] in
            guard self?.generation == id, self?.onsetID == onset, self?.prediction?.count == count,
                  self?.budget.allowsLiveWork == true else { return }
            await engine.stopWarm()
            guard self?.generation == id, self?.onsetID == onset, self?.prediction?.count == count,
                  self?.budget.allowsLiveWork == true,
                  let audio = self?.segmenter?.tentativeAudio() else { return }
            // A failed guess is retried normally only if the endpoint is confirmed.
            guard let reading = try? await Self.readLive(audio, with: engine),
                  let self, self.generation == id else { return }
            self.audioAvailable()
            guard self.generation == id, self.onsetID == onset, self.prediction?.count == count else { return }
            self.prediction = (count, reading)
            if case .words(let text) = reading, self.speechActive, self.status == .recording, !text.isEmpty {
                self.onTentativeTranscript?(text)
            }
        }
    }

    /// Only one section can be outstanding. If the engine falls behind, the
    /// remaining tail goes through its native whole-recording splitter on finish.
    private func advanceRecording(generation id: Int) {
        guard !sectionBusy, retrySection == nil, let audio = segmenter?.takeSection() else { return }
        sectionBusy = true
        enqueue { [weak self, engine] in
            guard self?.generation == id else { return }
            await engine.stopWarm()
            guard self?.generation == id else { return }
            do {
                let text = try await engine.transcribe(audio)
                guard let self, self.generation == id else { return }
                if !text.isEmpty { self.sections.append(text) }
                self.sectionBusy = false
                self.advanceRecording(generation: id)
            } catch {
                guard self?.generation == id else { return }
                self?.retrySection = audio
                self?.sectionBusy = false
            }
        }
    }

    private func enqueueTranscription(_ samples: [Float]?, generation id: Int, endsSession: Bool = false) {
        let utterance = onsetID
        if let samples, samples.count >= SpeechSegmenter.minimumSamples { pendingAudio[utterance] = samples }
        enqueue { [weak self, engine] in
            await engine.stopWarm()
            guard self?.generation == id else { return }
            if let samples = self?.pendingAudio.removeValue(forKey: utterance) {
                let result: Result<Reading, Error>
                do {
                    if self?.onsetID == utterance, let prediction = self?.prediction,
                       prediction.count == samples.count, let reading = prediction.reading {
                        result = .success(reading)
                    } else if self?.continuous == true {
                        result = .success(try await Self.readLive(samples, with: engine))
                    } else {
                        let audio = self?.retrySection.map { $0 + samples } ?? samples
                        let text = try await engine.transcribe(audio)
                        guard let self, self.generation == id else { return }
                        let fullText = self.sections.isEmpty ? text : (self.sections + [text]).filter { !$0.isEmpty }.joined(separator: " ")
                        result = .success(.words(fullText.trimmed))
                        self.sections = []
                        self.retrySection = nil
                    }
                } catch {
                    result = .failure(error)
                }
                guard let self, self.generation == id else { return }
                // Completion can outrun the coalesced capture notification. Apply queued
                // corrections and capture failures before committing either result.
                if self.continuous { self.audioAvailable() }
                guard self.generation == id, self.status != .idle, utterance >= self.phraseStart else { return }
                let current = self.onsetID == utterance
                if current { self.prediction = nil }
                switch result {
                case .success(.words(let words)):
                    self.complete(words, onset: utterance, current: current)
                case .success(.unclear(let question)):
                    // Do not turn part of a condition or negation into a
                    // standalone action, or prompt over a newer utterance.
                    if current, self.fragment == nil {
                        self.segmenter?.acceptBoundary()
                        self.onUncertainMovement?(question)
                    }
                case .failure(let error):
                    guard current else { return }
                    self.fail(error, generation: id)
                    return
                }
            }
            guard let self, self.generation == id else { return }
            if endsSession { self.enterIdle() }
            else if self.canRelease, self.onsetID == utterance { self.scheduleRelease() }
        }
    }

    private func complete(_ words: String, onset: Int, current: Bool) {
        // Decodes are serial. Retain an unfinished condition even when
        // its continuation arrived first. Superseded complete commands
        // must never be joined to new instructions such as “Stop”.
        let text = fragment.map { $0.text + " " + words } ?? words
        fragment = nil
        if continuous, (!current || segmenter?.canContinue == true), LiveVoice.unfinished(text) {
            fragment = (onset, text)
        } else if current {
            segmenter?.acceptBoundary()
            if !text.isEmpty { onTranscript?(text) }
        }
    }

    private func fail(_ error: Error, generation id: Int) {
        guard generation == id, status != .idle else { return }
        cancel()
        if generation == id + 1 { onError?(error) }
    }

    private func enterIdle() {
        scheduleRelease()
        setStatus(.idle)
    }

    private var canRelease: Bool { status == .idle || status == .recording && continuous && !speechActive }

    private func scheduleRelease() {
        let id = generation
        let delay: Duration = switch budget {
        case .normal: expiry
        case .lowPower, .thermalLimit: min(.seconds(30), expiry)
        case .memoryPressure: .zero
        }
        deadline = DelayedAction(after: delay) { [weak self] in
            guard let self, self.generation == id else { return }
            self.releaseIfIdle()
        }
    }

    /// The expiry timer and macOS memory-pressure notifications use the same
    /// queue. A recording started while the unload is pending supersedes it.
    public func releaseIfIdle() {
        guard canRelease else { return }
        deadline = nil
        let id = generation
        let onset = onsetID
        enqueue { [weak self, engine] in
            guard let self, self.generation == id, self.onsetID == onset, self.canRelease else { return }
            await engine.unload()
        }
    }

    private func setStatus(_ value: Status) {
        guard status != value else { return }
        status = value
        onStatusChange?(value)
    }

    private func enqueue(_ work: @escaping @MainActor () async -> Void) {
        let previous = engineQueue
        engineQueue = Task {
            await previous?.value
            await work()
        }
    }
}

protocol SpeechEngine: Sendable {
    func load() async throws
    func startWarm() async
    func stopWarm() async
    func transcribe(_ samples: [Float]) async throws -> String
    func unload() async
}

struct NanoEngine: SpeechEngine {
    static let quietPeak: Float = 0.05
    static let context = SpeechSegmenter.sampleRate * 3 / 10
    let transcriber: CohereTranscriber
    init(folder: URL) {
        // Preload false only stores the folder; no weights or GPU pipelines are created.
        transcriber = try! CohereTranscriber(folder: folder, preload: false)
    }
    func load() async throws { try await transcriber.load() }
    func startWarm() async { await transcriber.startKeepingWarm(interval: .milliseconds(900)) }
    func stopWarm() async { await transcriber.stopKeepingWarm() }
    func transcribe(_ samples: [Float]) async throws -> String {
        try await transcriber.transcribe(Self.recognitionSamples(samples), mode: .clean, language: "en").text
    }

    // Keep quiet consonants above the encoder's log floor. Preserve Nano's -60 dBFS
    // silence rejection and never feed amplified audio back to the speech detector.
    static func recognitionSamples(_ samples: [Float]) -> [Float] {
        guard !samples.isEmpty else { return samples }
        let peak = vDSP.maximumMagnitude(samples)
        guard peak >= 0.001, peak < quietPeak else { return samples }
        var audio = vDSP.multiply(min(10, 0.25 / peak), samples)
        // Preserve onset alignment. Quiet context after the last consonant
        // is part of the decode only, never extra time spent listening.
        let tail = min(context, SpeechSegmenter.sampleRate - audio.count)
        if tail > 0 { audio.append(contentsOf: repeatElement(0, count: tail)) }
        return audio
    }

    func unload() async { await transcriber.unload() }
}
