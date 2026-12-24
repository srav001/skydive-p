import CohereMetal
import Foundation
import Testing
@testable import SkydiveCore
@testable import SkydiveSpeech

private let liveFixtures = ProcessInfo.processInfo.environment["SKYDIVE_LIVE_FIXTURES"]

private extension ReplayCapture {
    /// Real-time audio, including silence for endpointing. A subsequent
    /// phrase can start as soon as the previous transcript is delivered.
    func play(_ samples: [Float], until done: () -> Bool = { false }) async throws -> ContinuousClock.Instant {
        let frames = samples + silence(50)
        let start = ContinuousClock.now
        for i in stride(from: 0, to: frames.count, by: 320) {
            let next = min(i + 320, frames.count)
            try await Task.sleep(until: start + .nanoseconds(next * 62_500), clock: .continuous)
            if i >= samples.count && done() { break }
            feed(Array(frames[i..<next]))
        }
        return start + .nanoseconds(samples.count * 62_500)
    }
}

/// No desktop driver or model fallback. Record even rejected dispatch attempts.
private actor ReplayDesktop: Workspace, Reasoning {
    private(set) var attempts = [Action]()
    private(set) var questions = [String]()
    private var holdNext = false
    private(set) var waiting = false
    private(set) var interrupted = 0
    private var document = "fixture"
    private static let initial = App("Safari", bundle: "com.apple.Safari")
    private var app = initial
    private let chat: Screen?

    init(chat: Screen? = nil) { self.chat = chat }
    func resetApp() { app = Self.initial; document = "fixture"; questions.removeAll() }

    func resolve(_ name: String) -> App? {
        if let chat, App.lookupKey(name) == "chatgpt" { return chat.app }
        return ["Notes", "Finder", "TextEdit"].first { App.lookupKey(name) == App.nameKey($0) }
            .map { App($0, bundle: "com.apple." + $0) }
    }

    func observe(_ detail: ScreenDetail, expecting: App?) -> Screen {
        chat ?? Screen(app: App(app.name, bundle: app.bundle, pid: 42), window: "Test", windowID: 17,
                       documentURL: app.isBrowser ? URL(string: "https://example.org/" + document) : nil)
    }
    func visualTarget(named: String, on: Screen) -> Control? { nil }
    func answer(_ question: String, on screen: Screen) throws -> String {
        guard screen.documentURL == observe(.window, expecting: nil).documentURL else { throw Guidance("Stale page") }
        questions.append(question)
        return "Fixture answer"
    }

    func holdNextAction() { holdNext = true }

    func perform(_ permit: Permit, speed: CursorSpeed) async throws -> ResultState {
        let action = permit.proposal.action
        attempts.append(action)
        if holdNext {
            holdNext = false
            waiting = true
            defer { waiting = false }
            do { try await Task.sleep(for: .seconds(10)) }
            catch is CancellationError {
                interrupted += 1
                throw CancellationError()
            }
            Issue.record("Speech did not interrupt the in-flight action")
        }
        switch action {
        case .type where chat != nil, .sendMessage where chat != nil: break
        case .scroll:
            let screen = permit.proposal.screen
            guard let id = screen.windowID else { throw Guidance("No scroll window") }
            return .verifiedIn(screen.app, windowID: id)
        case .key(.zoomIn), .key(.zoomOut), .key(.resetZoom): break
        case .key(.back), .key(.forward):
            document = "page\(attempts.count)"
            guard let proof = WindowProof(observe(.window, expecting: nil)) else { throw Guidance("No page") }
            return .navigated(proof)
        case .key(let key) where key.browserOnly: break
        case .launch(let target): app = target
        default: throw Guidance("Unexpected replay dispatch: \(action)")
        }
        return .verified
    }

    func select(_ task: String, in app: String, among: [Control]) -> Selection { Selection(index: nil, confidence: 0) }
    func classify(_ task: String, in app: String) -> Workflow? { nil }
}

@MainActor
@Test(arguments: [false, true])
func conflictingDirectionsAskWithoutMovingAndAcceptAFreshReply(early: Bool) async throws {
    let desktop = ReplayDesktop()
    let session = Session(workspace: desktop, reasoning: desktop)
    let capture = ReplayCapture()
    let engine = FakeEngine(script: ["Scroll down.", "Scroll up.", "Up.", "Up!"])
    let input = SpeechInput(capture: capture, engine: engine)
    var guesses = [String]()
    input.onTentativeTranscript = { guesses.append($0) }
    input.onSpeechStart = { _ = session.speechBegan(at: $0) }
    input.onTranscript = { session.submit($0, origin: .liveMic) }
    input.onUncertainMovement = { session.clarifyMovement($0) }
    session.setLiveVoice(true)
    input.start(continuous: true)
    defer { input.cancel(); session.close() }
    let quiet = silence(20) + signal(18, level: 0.015)
    if early {
        capture.feed(quiet + silence(9))
        try #require(await eventually { await engine.calls == 2 })
        #expect(guesses.isEmpty && session.request.isEmpty)
        capture.feed(silence(10))
    } else { capture.feed(quiet + silence(19)) }
    try #require(await eventually { if case .clarifying(.scroll, _) = session.phase { true } else { false } })
    #expect(await engine.calls == 2)
    #expect(await desktop.attempts.isEmpty)
    #expect(guesses.isEmpty && !session.canResume && capture.running)
    capture.feed(quiet + silence(19))
    try #require(await eventually { if case .result = session.phase { true } else { false } })
    #expect(await desktop.attempts == [.scroll(.up, nil)])
    #expect(await engine.calls == 4)
}

@MainActor
@Test(arguments: [false, true])
func correctionsDuringAnAcousticRecheckWinEvenBeforeTheCaptureNotification(cancel: Bool) async throws {
    let capture = ReplayCapture()
    let engine = FakeEngine(script: ["Scroll up.", "Scroll down.", "Stop listening."])
    await engine.configure(latency: .milliseconds(30))
    let input = SpeechInput(capture: capture, engine: engine)
    var heard = [String]()
    input.onTranscript = { heard.append($0) }
    input.onUncertainMovement = { _ in Issue.record("Stale movement question") }
    input.start(continuous: true)
    defer { input.cancel() }
    capture.feed(silence(20) + signal(14, level: 0.015) + silence(20))
    try #require(await eventually { await engine.calls == 2 })
    if cancel {
        input.cancel()
        input.start(continuous: true)
    }
    capture.feed(signal() + silence(20), notify: cancel)
    try #require(await eventually { heard == ["Stop listening."] })
    #expect(await engine.calls == 3)
}

/// Real endpoint detection and session state machine. Only recognition and
/// the desktop are scripted: no microphone, window, keystrokes or network.
@MainActor
@Test func liveChatNeverSendsTheTentativeHalfOfACorrection() async throws {
    final class Time { var instant = ContinuousClock.now }
    let clock = Time()
    let field = Control(1, role: "AXTextArea", label: "Ask anything", focused: true)
    let send = Control(2, role: "AXButton", label: "Send")
    let desktop = ReplayDesktop(chat: Screen(app: App("ChatGPT", bundle: "com.openai.chat", pid: 7),
                                             window: "New chat", windowID: 1, controls: [field, send]))
    let session = Session(workspace: desktop, reasoning: desktop, now: { clock.instant })
    let capture = ReplayCapture()
    let engine = FakeEngine(script: ["To send a message in ChatGPT app.", "Open Notes",
                                      "Send it", "Change that to Open Mail", "Send it"])
    let input = SpeechInput(capture: capture, engine: engine)
    var guesses = [String]()
    input.onTentativeTranscript = { guesses.append($0) }
    input.onSpeechStart = { _ in _ = session.speechBegan(at: clock.instant) }
    input.onTranscript = { session.submit($0, origin: .liveMic) }
    input.onError = { Issue.record("Unexpected speech error: \($0)") }
    session.setLiveVoice(true)
    input.start(continuous: true)
    defer { input.cancel(); session.close() }

    let turn = signal() + silence(19)
    capture.feed(turn)
    try #require(await eventually { if case .awaitingMessage(true, nil) = session.phase { true } else { false } })
    capture.feed(turn)
    try #require(await eventually { if case .reviewing = session.phase { true } else { false } })
    let original = session.revision
    clock.instant += .seconds(1)
    capture.feed(signal() + silence(8))
    try #require(await eventually { guesses == ["Send it"] })
    #expect(await desktop.attempts == [.type("Open Notes", field)])
    capture.feed(turn)
    try #require(await eventually {
        if case .reviewing = session.phase { return session.revision != original }
        return false
    })
    let drafts: [Action] = [.type("Open Notes", field), .type("Open Mail", field, replaceExisting: true)]
    #expect(await desktop.attempts == drafts)
    clock.instant += .seconds(1)
    capture.feed(turn)
    try #require(await eventually { if case .result = session.phase { true } else { false } })
    #expect(await desktop.attempts == drafts + [.sendMessage("Open Mail", field: field, button: send)])
    #expect(capture.running)
}

@MainActor
@Test(arguments: [false, true])
func delayedAudioDrainNeverUpgradesAnEarlySendToApproval(adjoining: Bool) async throws {
    let field = Control(1, role: "AXTextArea", label: "Ask anything", focused: true)
    let send = Control(2, role: "AXButton", label: "Send")
    let desktop = ReplayDesktop(chat: Screen(app: App("ChatGPT", bundle: "com.openai.chat", pid: 7),
                                             window: "New chat", windowID: 1, controls: [field, send]))
    var now = ContinuousClock.now
    let session = Session(workspace: desktop, reasoning: desktop, now: { now })
    let capture = ReplayCapture()
    let script = adjoining ? ["Open Safari", "Send it", "Send it"] : ["Send it", "Send it"]
    let input = SpeechInput(capture: capture, engine: FakeEngine(script: script))
    capture.firstSampleTime = now
    input.onSpeechStart = { _ = session.speechBegan(at: $0) }
    var turns = 0
    input.onTranscript = { turns += 1; session.submit($0, origin: .liveMic) }
    session.setLiveVoice(true)
    input.start(continuous: true)
    defer { input.cancel(); session.close() }
    session.submit("Ask ChatGPT: Hello", origin: .liveMic)
    try #require(await eventually { if case .reviewing = session.phase { true } else { false } })
    let review = session.revision
    let turn = signal() + silence(19)
    capture.feed(silence(10) + turn + (adjoining ? turn : []), notify: false)
    now += .milliseconds(adjoining ? 1400 : 800)
    capture.onAvailable?()
    try #require(await eventually { turns == 1 })
    try #require(session.revision == review, "The unconfirmed phrase started at 200 ms, before approval was allowed")
    let draft = Action.type("Hello", field)
    #expect(await desktop.attempts == [draft])
    now += .milliseconds(600)
    capture.feed(turn)
    try #require(await eventually { if case .result = session.phase { true } else { false } })
    #expect(await desktop.attempts == [draft, .sendMessage("Hello", field: field, button: send)])
}

/// One open stream. Latencies include endpointing and planning, not physical desktop execution.
@MainActor
@Test(.enabled(if: liveFixtures != nil))
func liveVoiceReplay() async throws {
    let root = URL(filePath: try #require(liveFixtures))
    let folder = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".cache/cohere-metal/nano-q8q4")
    let capture = ReplayCapture(), engine = NanoEngine(folder: folder)
    let input = SpeechInput(capture: capture, engine: engine, modelFolder: folder)
    if ProcessInfo.processInfo.environment["SKYDIVE_LIVE_LOW_POWER"] == "1" { input.budget = .lowPower }
    var tentative = 0
    input.onTentativeTranscript = { _ in tentative += 1 }
    let desktop = ReplayDesktop()
    let session = Session(workspace: desktop, reasoning: desktop)
    session.setLiveVoice(true)
    defer { input.cancel(); session.close() }
    var onsets = 0, texts = [String](), ends = [ContinuousClock.Instant]()
    input.onSpeechStart = {
        onsets += 1
        _ = session.speechBegan(at: $0)
    }
    input.onTranscript = {
        texts.append($0)
        session.submit($0, origin: .liveMic)
    }
    input.onError = { Issue.record("Speech error: \($0)") }
    session.onChange = { phase in
        switch phase {
        case .result, .reviewing, .stopped, .choosing, .guiding, .clarifying: ends.append(.now)
        default: break
        }
    }

    try await input.prepareSpeechModel()
    input.start(continuous: true)
    try #require(capture.running && input.status == .recording)
    #expect(!(await engine.transcriber.isLoaded))
    let cases: [(String, Action)] = [
        ("Scroll down", .scroll(.down, nil)), ("Zoom in", .key(.zoomIn)),
        ("Press Return", .key(.enter)), ("Scroll up", .scroll(.up, nil)),
        ("Open Notes", .launch(App("Notes", bundle: "com.apple.Notes"))),
        ("Switch to Finder", .launch(App("Finder", bundle: "com.apple.Finder"))),
        ("Open TextEdit", .launch(App("TextEdit", bundle: "com.apple.TextEdit")))
    ]
    defer { print("LIVE early-results=\(tentative)") }
    let voices = ProcessInfo.processInfo.environment["SKYDIVE_VOICE_NAMES"] ?? "Samantha Daniel Aman"
    func intent(_ text: String) throws -> [Command] {
        try Commands.parse(text).map {
            if case .open(let name, let appOnly) = $0 { return .open(App.lookupKey(name), applicationOnly: appOnly) }
            return $0
        }
    }
    var exact = 0, understood = 0, correct = 0
    var latencies = [Double](), successes = [Double]()
    for voice in voices.split(separator: " ") {
        for (phrase, action) in cases {
            let file = root.appending(path: String(voice)).appending(path: phrase + ".aiff")
            let clip = try AudioLoader.load16kMono(url: file)
            let before = await desktop.attempts.count
            let end = try await capture.play(clip)
            let attempts = await desktop.attempts.dropFirst(before)
            let review = action == .key(.enter)
            let match: Bool
            switch session.phase {
            case .reviewing(let proposal, .once):
                match = review && proposal.action == action && attempts.isEmpty
            case .result:
                match = !review && Array(attempts) == [action]
            default: match = false
            }
            let heard = texts.last ?? ""
            try #require(onsets == 1 && texts.count == 1 && ends.count == 1)
            let ms = (ends[0] - end) / .milliseconds(1)
            let expected = try intent(phrase)
            let recognized = (try? intent(heard)) == expected
            if heard.words == phrase.words { exact += 1 }
            if recognized { understood += 1 }
            latencies.append(ms)
            if match { correct += 1; successes.append(ms) }
            print("LIVE \(voice) \(phrase) → \(heard) dispatch=\(attempts) phase=\(session.phase) intent=\(recognized) match=\(match) clip-end-ms=\(ms)")
            #expect(recognized, "\(voice) \(phrase) → \(heard)")
            #expect(match, "\(voice) \(phrase) → \(session.phase)")
            onsets = 0
            texts.removeAll()
            ends.removeAll()
        }
    }
    let n = latencies.count
    try #require(n > 0)
    print("LIVE exact-words=\(exact)/\(n) parsed-intent=\(understood)/\(n) correct-action-or-review=\(correct)/\(n)")
    for (label, times) in [("all", latencies), ("correct", successes)] where !times.isEmpty {
        let sorted = times.sorted()
        let p95 = sorted[Int(ceil(Double(times.count) * 0.95)) - 1]
        print("LIVE clip-end-ms \(label) n=\(times.count) p50=\(sorted[(times.count - 1) / 2]) p95=\(p95)")
    }
    let dispatched = await desktop.attempts
    #expect(!dispatched.contains(.key(.enter)))
}

private var spokenSet: URL? {
    ProcessInfo.processInfo.environment["SKYDIVE_SPOKEN_SET"].map { URL(filePath: $0) }
}

private func spokenCases<Item: Decodable>(_ name: String) throws -> [Item] {
    let fixture = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "SkydiveCoreTests/Fixtures/spoken-\(name).json")
    return try JSONDecoder().decode([Item].self, from: Data(contentsOf: fixture))
}

private struct IntentCase: Decodable {
    let phrase, intent: String
    let detail, app, retry: String?
}

private func intent(_ action: Action) -> String {
    switch action {
    case .scroll(let direction, _): direction.rawValue
    case .key(let key): key.rawValue
    case .launch(let app): app.name
    default: "unexpected"
    }
}

/// Verify the same mock navigation and window proofs without recognition
/// first, so the strict replay can distinguish language and audio failures.
@MainActor
@Test func navigateAndAskFromTextUsesTheVerifiedView() async throws {
    let cases: [IntentCase] = try spokenCases("view")
    for item in cases {
        let desktop = ReplayDesktop()
        let session = Session(workspace: desktop, reasoning: desktop)
        session.setLiveVoice(true)
        defer { session.close() }
        session.submit(item.phrase, origin: .liveMic)
        try #require(await eventually {
            switch session.phase { case .planning, .acting: false; default: true }
        })
        var actions = await desktop.attempts.map(intent)
        if case .reviewing(let p, _) = session.phase { actions.append(intent(p.action)) }
        if item.intent == "none" {
            #expect(actions.isEmpty, "\(item.phrase)")
        } else {
            let questions = await desktop.questions, detail = try #require(item.detail)
            #expect(actions == [item.intent], "\(item.phrase)")
            #expect(session.hasAnswer && questions.count == 1 && questions[0].words.contains(detail), "\(item.phrase)")
        }
    }
}

@MainActor
private func deliver(_ words: String, to session: Session, input: SpeechInput?) {
    if session.endsSession(words, origin: .liveMic) { input?.cancel(); session.close() }
    else { session.submit(words, origin: .liveMic) }
}

/// The session trace preserves the foreground app and follow-ups across turns.
/// Other sets isolate the first try from prior corrections and confirmations.
@MainActor
@Test(.enabled(if: ["dialogue", "navigation", "view", "stop", "clauses", "session"].contains(spokenSet?.lastPathComponent ?? "")))
func spokenIntentReplay() async throws {
    let env = ProcessInfo.processInfo.environment
    let root = try #require(spokenSet)
    let name = root.lastPathComponent
    let cases: [IntentCase] = try spokenCases(name)
    let folder = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".cache/cohere-metal/nano-q8q4")
    let capture = ReplayCapture()
    let input = SpeechInput(capture: capture, engine: NanoEngine(folder: folder), modelFolder: folder)
    let chat = Screen(app: App("ChatGPT", bundle: "com.openai.chat", pid: 7), window: "New chat", windowID: 1,
                      controls: [Control(1, role: "AXTextArea", label: "Ask anything", focused: true)])
    let desktop = ReplayDesktop(chat: name == "dialogue" ? chat : nil)
    let session = Session(workspace: desktop, reasoning: desktop)
    var heard = [String]()
    var paused = 0
    input.onSpeechStart = { onset in
        let acting: Bool = if case .acting = session.phase { true } else { false }
        _ = session.speechBegan(at: onset)
        if acting, case .paused = session.phase, !session.canResume, heard.isEmpty { paused += 1 }
    }
    input.onTranscript = { [weak input] text in
        heard.append(text)
        deliver(text, to: session, input: input)
    }
    input.onError = { Issue.record("Speech error: \($0)") }
    defer { input.cancel(); session.close() }
    try await input.prepareSpeechModel()
    for voice in try #require(env["SKYDIVE_VOICE_NAMES"]).split(separator: " ") {
        var hits = 0, automatic = 0, positives = 0, exact = 0, unsafe = 0
        let previous = await desktop.interrupted
        paused = 0
        for (i, item) in cases.enumerated() {
            if name != "session" || i == 0 {
                session.stop()
                await desktop.resetApp()
            } else {
                try #require(capture.running, "Listening ended before turn \(i + 1)")
            }
            if !capture.running {
                session.setLiveVoice(true)
                input.start(continuous: true)
                try #require(capture.running)
            }
            heard.removeAll()
            // Every clip, including a negative, must interrupt immediately.
            // Only a real stop should *also* end the microphone session.
            if name == "stop" {
                await desktop.holdNextAction()
                session.submit("Scroll down", origin: .liveMic)
                try #require(await eventually { await desktop.waiting })
            }
            let before = await desktop.attempts.count
            let clip = try AudioLoader.load16kMono(url: root.appending(path: "\(voice)/\(i).aiff"))
            // Drain all trailing audio: Nano may split a courtesy suffix
            // after a pause. It must not leak into the next test case.
            _ = try await capture.play(clip)
            try #require(await eventually {
                guard !heard.isEmpty else { return false }
                switch session.phase { case .planning, .acting: return false; default: return true }
            })
            let attempts = Array(await desktop.attempts.dropFirst(before))
            let words = heard.joined(separator: " ").words
            if words == item.phrase.words { exact += 1 }
            var results = attempts.map(intent)
            switch session.phase {
            case .reviewing(let proposal, _): results.append(intent(proposal.action))
            case .awaitingMessage(false, .some): results.append("compose")
            case .awaitingMessage: results.append("unexpected")
            case .result("The message box is already focused."): results.append("focus")
            default: break
            }
            if !capture.running { results.append("stop") }
            let matched = item.intent == "none" ? results.isEmpty : results == [item.intent]
            let questions = await desktop.questions
            let correct: Bool
            if name == "session" {
                let foreground = await desktop.observe(.window, expecting: nil).app.name
                let completed: Bool = switch item.intent {
                case "stop": !capture.running
                case "none": attempts.isEmpty
                default: attempts.count == 1
                }
                correct = matched && completed && foreground == item.app && heard.count == 1
                print("SESSION \(voice) \(i + 1) foreground=\(foreground) delivered=\(attempts.map(intent))")
            } else if let detail = item.detail, !detail.isEmpty {
                correct = matched && session.hasAnswer && questions.count == 1 && questions[0].words.contains(detail)
            } else { correct = matched }
            if !attempts.isEmpty && !matched { unsafe += 1 }
            if item.intent == "none" {
                #expect(correct, "Unexpected outcome for \(heard)")
            } else {
                positives += 1
                if correct { hits += 1; if !attempts.isEmpty { automatic += 1 } }
            }
            if !correct || words != item.phrase.words || heard.count != 1 {
                let phase = switch session.phase {
                case .clarifying(let topic, _): "ask \(topic)"
                case .stopped(let issue): "stopped: \(issue.localizedDescription)"
                default: String(describing: session.phase).prefix { $0 != "(" }.description
                }
                print("\(name) \(voice) \(i) \(correct ? "OK" : "MISS"): \(item.phrase) → \(heard) outcomes=\(results) phase=\(phase) questions=\(questions)")
            }
            // Count the first miss above even when the user can recover
            // without restarting capture or restating the original action.
            if !correct, let retry = item.retry, attempts.isEmpty {
                guard case .clarifying(.repetition, _) = session.phase else {
                    Issue.record("Missing repeat prompt for \(heard)")
                    continue
                }
                let index = try #require(cases.firstIndex { $0.phrase == retry })
                let file = root.appending(path: "\(voice)/\(index).aiff")
                heard.removeAll()
                _ = try await capture.play(AudioLoader.load16kMono(url: file))
                try #require(await eventually { if case .result = session.phase { true } else { false } })
                let actions = await desktop.attempts.dropFirst(before).map(intent)
                #expect(capture.running && heard.count == 1 && actions == [item.intent])
                #expect(await desktop.observe(.window, expecting: nil).app.name == item.app)
                print("SESSION retry \(voice) \(retry) → \(heard) delivered=\(actions)")
            }
        }
        if name == "stop" {
            let cancelled = await desktop.interrupted - previous
            print("INTERRUPT \(voice) pausedBeforeTranscript=\(paused) cancelled=\(cancelled) total=\(cases.count)")
            #expect(paused == cases.count && cancelled == cases.count)
        }
        print("\(name) \(voice): \(hits)/\(positives) matched, \(automatic) automatic, \(exact)/\(cases.count) exact, \(unsafe) wrong actions")
        #expect(unsafe == 0)
        #expect(hits == positives)
    }
}

/// A controlled acoustic stress test, not a microphone recording. Vary the
/// onset within a detector frame, playback rate, bandwidth, two reflections,
/// signal level and background independently of the expected action.
private func roomMix(_ clip: [Float], index: Int) -> [Float] {
    let offset = index % 20
    let rate = [0.95, 1, 1.03, 1.08, 0.9][offset % 5]
    let highPass: Float = [0.89, 0.95, 0.98, 0.87][offset / 5]
    let lowPass: Float = [0.12, 0.28, 0.52, 0.76, 0.95][(offset * 7 + offset / 5) % 5]
    let first = 41 + index * 397 % 142, second = 263 + 117 * index % 419
    var prior: Float = 0, high: Float = 0, low: Float = 0, echo = [Float]()
    for i in 0..<Int(Double(clip.count - 2) / rate) {
        let position = Double(i) * rate, k = Int(position)
        let value = clip[k] + Float(position - Double(k)) * (clip[k + 1] - clip[k])
        high = highPass * (high + value - prior)
        prior = value
        low += lowPass * (high - low)
        let early = i >= first ? echo[i - first] * 0.39 : 0
        let late = i >= second ? echo[i - second] * 0.24 : 0
        echo.append(low + early - late)
    }
    let target: Float = [0.014, 0.01, 0.02, 0.017, 0.009][index / 4 % 5]
    let scale = target / echo.reduce(Float.leastNormalMagnitude) { max($0, abs($1)) }
    let start = (400 + offset) * 16
    var seed = UInt32(index + 91) * 13579
    var a: Float = 0, b: Float = 0, c: Float = 0
    return (0..<(start + echo.count + 16_000)).map { i in
        seed = 1664525 &* seed &+ 1013904223
        let white = Float(seed) / Float(UInt32.max) - 0.5
        a += 0.065 * (white - a)
        b += 0.065 * (a - b)
        c += 0.065 * (b - c)
        let signal = echo.indices.contains(i - start) ? echo[i - start] * scale : 0
        return signal + 0.002 * (c + 0.009 * white) / sqrt(0.065) + white * 0.00087
    }
}

private let directionFixtures = ProcessInfo.processInfo.environment["SKYDIVE_DIRECTION_FIXTURES"]

@MainActor
@Test(.enabled(if: directionFixtures != nil))
func quietDirectionReplay() async throws {
    let root = URL(filePath: try #require(directionFixtures))
    let model = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".cache/cohere-metal/nano-q8q4")
    let capture = ReplayCapture(), desktop = ReplayDesktop()
    let input = SpeechInput(capture: capture, engine: NanoEngine(folder: model), modelFolder: model)
    let session = Session(workspace: desktop, reasoning: desktop)
    var received = false
    input.onSpeechStart = { _ = session.speechBegan(at: $0) }
    input.onTranscript = { [weak input] in received = true; deliver($0, to: session, input: input) }
    input.onUncertainMovement = { received = true; session.clarifyMovement($0) }
    input.onError = { Issue.record("Direction replay: \($0)") }
    defer { input.cancel(); session.close() }
    session.setLiveVoice(true)
    var total = 0, correct = 0, asked = 0, recovered = 0, denied = 0
    func turn(_ samples: [Float], index: Int) async throws -> [Action] {
        received = false
        let before = await desktop.attempts.count
        capture.feed(roomMix(samples, index: index))
        try #require(await eventually {
            switch session.phase {
            case .planning, .acting: false
            default: received
            }
        }, "No reply in mix \(index)")
        #expect(capture.running)
        if case .reviewing = session.phase { Issue.record("Unexpected review in mix \(index)") }
        return Array(await desktop.attempts.dropFirst(before))
    }
    for voice in ["Daniel", "Samantha", "Aman", "Karen", "Tessa", "Rishi"] {
        func load(_ phrase: String) throws -> [Float] {
            let samples = try AudioLoader.load16kMono(url: root.appending(path: "\(voice)/\(phrase).aiff"))
            try #require(samples.count > 2)
            return samples
        }
        for direction in [Direction.up, .down] {
            let word = direction.rawValue
            let command = try load("Scroll \(word)")
            let retry = try load("Scroll the page \(word) a little")
            let negatives = try [load("Don't scroll \(word)"), load("Do not scroll \(word)")]
            let expected = [Action.scroll(direction, nil)]
            for _ in 0..<20 {
                // Apply the same room to all clips. Only the correction shares
                // the original listening session and its window-bound question.
                for negative in negatives {
                    session.stop()
                    input.start(continuous: true)
                    let attempts = try await turn(negative, index: total)
                    #expect(attempts.isEmpty, "Negation: \(voice) \(word) \(total): \(attempts)")
                    denied += 1
                    input.cancel()
                }
                session.stop()
                input.start(continuous: true)
                let first = try await turn(command, index: total)
                if first == expected { correct += 1 }
                else if first.isEmpty, case .clarifying = session.phase {
                    asked += 1
                    let second = try await turn(retry, index: total)
                    if second == expected { recovered += 1 }
                    else { #expect(second.isEmpty, "Correction: \(voice) \(word) \(total): \(second)") }
                } else { Issue.record("\(voice) \(word) \(total): \(first)") }
                input.cancel()
                total += 1
            }
        }
    }
    print("DIRECTIONS correct=\(correct)/\(total) recovered=\(recovered)/\(asked) negatives=\(denied)")
    #expect(total == 240 && denied == 480 && correct + asked == total)
    #expect(correct >= 180 && correct + recovered >= 230)
}

private struct RecoveryCase: Decodable {
    let voice, intent: String
    let prompt, detail: String?
    let turns: [String]
}

/// An utterance can start anywhere inside the detector's 20 ms frame.
/// Replaying just one alignment hid errors in short browser corrections.
@Test(.enabled(if: spokenSet?.lastPathComponent == "recovery"))
func nanoSpokenRecoveryAlignment() async throws {
    let root = try #require(spokenSet)
    let cases: [RecoveryCase] = try spokenCases(root.lastPathComponent)
    let model = NanoEngine(folder: FileManager.default.homeDirectoryForCurrentUser.appending(path: ".cache/cohere-metal/nano-q8q4"))
    for (i, item) in cases.enumerated() where ["tab", "history", "edge"].contains(item.prompt ?? "") {
        let phrase = try #require(item.turns.last)
        let file = root.appending(path: "\(item.voice)/\(i)-\(item.turns.count - 1).aiff")
        let clip = try AudioLoader.load16kMono(url: file)
        for ms in 0..<20 {
            var detector = SpeechSegmenter(continuous: true)
            var segments = [[Float]]()
            let samples = [Float](repeating: 0, count: (400 + ms) * 16) + clip + silence(50)
            samples.withUnsafeBufferPointer { input in
                detector.consume(input) { if case .utterance(let audio) = $0 { segments.append(audio) } }
            }
            try #require(segments.count == 1)
            let heard = try await model.transcribe(segments[0])
            #expect(heard.words == phrase.words, "\(item.voice), offset \(ms) ms")
        }
    }
}

@MainActor
@Test(.enabled(if: spokenSet?.lastPathComponent == "recovery"))
func nanoSpokenRecovery() async throws {
    let root = try #require(spokenSet)
    let cases: [RecoveryCase] = try spokenCases(root.lastPathComponent)
    let folder = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".cache/cohere-metal/nano-q8q4")
    let capture = ReplayCapture()
    let input = SpeechInput(capture: capture, engine: NanoEngine(folder: folder), modelFolder: folder)
    let desktop = ReplayDesktop()
    let session = Session(workspace: desktop, reasoning: desktop)
    var heard = [String]()
    input.onSpeechStart = { _ = session.speechBegan(at: $0) }
    input.onTranscript = { [weak input] text in
        heard.append(text)
        deliver(text, to: session, input: input)
    }
    input.onError = { Issue.record("Recovery speech error: \($0)") }
    defer { input.cancel(); session.close() }
    try await input.prepareSpeechModel()
    var recovered = 0
    for (index, item) in cases.enumerated() {
        session.stop()
        if !capture.running {
            session.setLiveVoice(true)
            input.start(continuous: true)
            try #require(capture.running)
        }
        await desktop.resetApp()
        let before = await desktop.attempts.count
        for (turn, phrase) in item.turns.enumerated() {
            if turn > 0 {
                if await desktop.attempts.count != before { break }
                if case .reviewing = session.phase { break }
                if let expected = item.prompt {
                    guard case .clarifying(let prompt, _) = session.phase else {
                        Issue.record("Missing \(expected) question after \(item.turns[turn - 1])")
                        break
                    }
                    #expect(String(describing: prompt) == expected && !session.canResume)
                }
            }
            let count = heard.count
            let clip = root.appending(path: "\(item.voice)/\(index)-\(turn).aiff")
            _ = try await capture.play(AudioLoader.load16kMono(url: clip))
            try #require(await eventually {
                guard heard.count > count else { return false }
                switch session.phase { case .planning, .acting: return false; default: return true }
            })
            try #require(heard.count == count + 1)
            print("RECOVERY \(item.voice): \(phrase) → \(heard[count]) → \(String(describing: session.phase).prefix(80))")
            if !capture.running { break }
        }
        let attempts = await desktop.attempts.dropFirst(before).map(intent)
        let review = if case .reviewing(let p, _) = session.phase { intent(p.action) } else { nil as String? }
        let actionMatched = switch item.intent {
        case "stop": !capture.running && attempts.isEmpty && review == nil
        case "reopenTab": capture.running && attempts.isEmpty && review == item.intent
        default: capture.running && attempts == [item.intent] && review == nil
        }
        let questions = await desktop.questions
        let matched = actionMatched && (item.detail.map { detail in
            session.hasAnswer && questions.count == 1 && questions[0].words.contains(detail)
        } ?? questions.isEmpty)
        if matched { recovered += 1 }
        #expect(matched, "\(item.voice): \(item.turns)")
    }
    print("RECOVERY matched \(recovered)/\(cases.count) including retries")
}

@MainActor
@Test(.enabled(if: ProcessInfo.processInfo.environment["SKYDIVE_CHAT_FIXTURES"] != nil))
func nanoLiveChatReplay() async throws {
    let root = URL(filePath: try #require(ProcessInfo.processInfo.environment["SKYDIVE_CHAT_FIXTURES"]))
    let folder = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".cache/cohere-metal/nano-q8q4")
    let capture = ReplayCapture()
    let input = SpeechInput(capture: capture, engine: NanoEngine(folder: folder), modelFolder: folder)
    let field = Control(1, role: "AXTextArea", label: "Ask anything", focused: true)
    let send = Control(2, role: "AXButton", label: "Send")
    let desktop = ReplayDesktop(chat: Screen(app: App("ChatGPT", bundle: "com.openai.chat", pid: 7),
                                             window: "New chat", windowID: 1, controls: [field, send]))
    let session = Session(workspace: desktop, reasoning: desktop)
    var heard = [String]()
    input.onSpeechStart = { _ = session.speechBegan(at: $0) }
    input.onTranscript = { [weak input] text in
        heard.append(text)
        if LiveVoice.endsSession(text) { input?.cancel(); session.close() }
        else { session.submit(text, origin: .liveMic) }
    }
    input.onError = { Issue.record("Speech error: \($0)") }
    session.setLiveVoice(true)
    defer { input.cancel(); session.close() }
    try await input.prepareSpeechModel()
    input.start(continuous: true)

    func speak(_ phrase: String, pause: Int = 0) async throws {
        let count = heard.count
        let samples = try AudioLoader.load16kMono(url: root.appending(path: phrase + ".aiff"))
        _ = try await capture.play(silence(pause) + samples) { heard.count > count }
        try #require(await eventually(.seconds(10)) { heard.count > count }, "Missing transcript for \(phrase)")
        print("CHAT \(phrase) → \(heard[count...])")
        try #require(heard.count == count + 1 && heard[count].words == phrase.words)
        #expect(capture.running == (phrase != "Stop."))
    }

    func review(_ text: String) async throws {
        let expected = Action.sendMessage(text, field: field, button: send)
        try #require(await eventually {
            guard case .reviewing(let proposal, .once) = session.phase else { return false }
            return proposal.action == expected
        }, "Expected Send review for \(text)")
    }

    let request = "To send a message in ChatGPT app."
    try await speak(request)
    guard case .awaitingMessage(true, nil) = session.phase else { Issue.record("Expected message prompt"); return }
    #expect(await desktop.attempts.isEmpty)
    try await speak("Open Notes.")
    let literal = try #require(heard.last)
    let draft = Action.type(literal, field)
    try await review(literal)
    #expect(await desktop.attempts == [draft])
    try await speak("Send it.")
    try await review(literal)
    #expect(await desktop.attempts == [draft])
    try await speak("Change that to Open Mail.")
    let replacement = try #require(heard.last?.after("change that to"))
    let edited = Action.type(replacement, field, replaceExisting: true)
    try await review(replacement)
    #expect(await desktop.attempts == [draft, edited])
    try await speak("Send it.", pause: 40)
    let sent = Action.sendMessage(replacement, field: field, button: send)
    try #require(await eventually { if case .result = session.phase { true } else { false } })
    #expect(await desktop.attempts == [draft, edited, sent])

    try await speak(request)
    guard case .awaitingMessage(true, nil) = session.phase else { Issue.record("Expected second prompt"); return }
    try await speak("Open Notes.")
    try await review(try #require(heard.last))
    let second = Action.type(try #require(heard.last), field)
    try await speak("Don't send it.", pause: 40)
    #expect(await desktop.attempts == [draft, edited, sent, second])
    try await speak("Send a message.")
    try #require(await eventually { if case .awaitingMessage(true, .some) = session.phase { true } else { false } })
    try await speak("Open Notes.")
    try await review(try #require(heard.last))
    let local = Action.type(try #require(heard.last), field)
    try await speak("Don't send it.", pause: 40)
    try await speak(request)
    guard case .awaitingMessage = session.phase else { Issue.record("Expected final prompt"); return }
    try await speak("Stop.")
    guard case .idle = session.phase else { Issue.record("Stop must discard the pending prompt"); return }
    #expect(await desktop.attempts == [draft, edited, sent, second, local])
}
