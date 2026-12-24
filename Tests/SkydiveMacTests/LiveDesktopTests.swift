import CohereMetal
import Foundation
import SkydiveCore
import Testing
@testable import SkydiveMac
@testable import SkydiveSpeech

/// Replace only the physical microphone. One continuous capture, real-time
/// 20 ms buffers, the production endpoint detector, Nano, planner and driver.
@MainActor
final class DesktopVoice: SpeechCapture {
    static let scrolls = [("Down", true), ("Scroll up", false),
                          ("Scroll down", true), ("Again", true), ("Keep scrolling", true),
                          ("The other way", false), ("Scroll up", false),
                          ("Scroll all the way down", true), ("Go to the top of the page", false)]
    static let cursor = ["Go to the end of the document", "Go to the beginning of the document",
                         "Move to the end of the line", "Move to the start of the line"]
    static let selectLine = "Select to the end of the line"
    static let departures = "Which flight is delayed"
    static let bus = "When does the bus leave"
    static let train = "Which train is on time"
    static let history = "Go back a page then go forward a page"
    static let backAndRead = "Go back a page then tell me which train is on time"
    static let forwardAndRead = "Go forward a page then read the project code"
    static let bottomAndRead = "Scroll to the bottom then read the project code"
    static let topAndRead = "Scroll to the top then read the project code"
    static let browserScrolls = [("Move down a little", true), ("Go to the very top of this page", false),
                                ("Take me to the bottom please", true), ("Move the page up a bit", false),
                                ("Take me back to the start of the page", false), ("Scroll down half a screen", true),
                                ("Scroll up half a screen", false), ("Scroll down as far as you can", true),
                                ("Jump to the beginning of this web page", false),
                                ("Down a little", true), ("Down a bit", true),
                                ("Up a little", false), ("Up a bit", false)]
    var onAvailable: (() -> Void)?
    var firstSampleTime: ContinuousClock.Instant?
    private var buffer = ArraySlice<Float>()
    private var running = false
    func prepare() {}
    func start() { running = true }
    func stop() { running = false }
    func drain(_ consume: (UnsafeBufferPointer<Float>) -> Void) {
        buffer.withUnsafeBufferPointer(consume)
        buffer = []
    }

    func connect(_ session: Session, fence: InputFence) async throws -> SpeechInput {
        let folder = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".cache/cohere-metal/nano-q8q4")
        let input = SpeechInput(capture: self, engine: NanoEngine(folder: folder), modelFolder: folder)
        if ProcessInfo.processInfo.isLowPowerModeEnabled { input.budget = .lowPower }
        input.onSpeechStart = { fence.interrupt(); _ = session.speechBegan(at: $0) }
        input.onError = { Issue.record("Desktop speech error: \($0)") }
        session.setLiveVoice(true)
        try await input.prepareSpeechModel()
        input.start(continuous: true)
        try #require(running && input.status == .recording)
        return input
    }

    func play(_ audio: [Float], from start: ContinuousClock.Instant) async throws {
        let frames = audio + [Float](repeating: 0, count: 8_000)
        for i in stride(from: 0, to: frames.count, by: 320) {
            let next = min(i + 320, frames.count)
            try await Task.sleep(until: start + .nanoseconds(next * 62_500), clock: .continuous)
            buffer = frames[i..<next]
            onAvailable?()
        }
    }

    /// Never forward a misrecognition to the real desktop. These are the
    /// only commands in the audio corpus with access to a live window.
    func say(_ phrase: String, in clips: URL, input: SpeechInput, session: Session, fence: InputFence) async throws -> String {
        try #require((Self.scrolls + Self.browserScrolls).contains { $0.0 == phrase } || Self.cursor.contains(phrase) || phrase == Self.selectLine ||
                     ["Scroll", "Go back a page", "Go forward a page", "What is the project code",
                      Self.departures, Self.bus, Self.train, Self.history, Self.backAndRead, Self.forwardAndRead,
                      Self.bottomAndRead, Self.topAndRead].contains(phrase))
        let audio = try AudioLoader.load16kMono(url: clips.appending(path: phrase + ".aiff"))
        var heard = [String]()
        let start = ContinuousClock.now
        let clipEnd = start + .nanoseconds(audio.count * 62_500)
        var submitted: ContinuousClock.Instant?
        let previous = session.onChange
        session.onChange = { phase in
            previous?(phase)
            guard let submitted else { return }
            switch phase {
            case .result, .clarifying:
                let now = ContinuousClock.now
                print("TIMING \(phrase): clip-end \(clipEnd.duration(to: now)) / dispatch+verify \(submitted.duration(to: now))")
            default: break
            }
        }
        input.onTranscript = { text in
            heard.append(text)
            guard heard.count == 1, text.words == phrase.words, fence.arm() else { return }
            submitted = .now
            session.submit(text, origin: .liveMic)
        }
        defer { input.onTranscript = nil; session.onChange = previous }
        try await play(audio, from: start)
        for _ in 0..<500 where heard.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        try #require(heard.map(\.words) == [phrase.words])
        let result = try await session.settleDesktopStep(timeout: .seconds(45))
        try #require(running && input.status == .recording)
        if case .stopped(let error) = result { throw error }
        if phrase == "Scroll" {
            guard case .clarifying(.scroll, _) = result else { throw Guidance("Missing direction prompt") }
            print("DUPLEX \(phrase) → \(LiveVoice.Question.scroll.prompt)")
            return LiveVoice.Question.scroll.prompt
        }
        guard case .result(let answer) = result else { throw Guidance("Unexpected review for \(phrase)") }
        print("DUPLEX \(phrase) → \(answer)")
        return answer
    }
}

@MainActor
func checkLiveDesktop(_ desktop: Desktop, session: Session, fence: InputFence, clips: URL,
                      signal: (String) async throws -> Void) async throws {
    try #require(Access.screen.granted)
    let voice = DesktopVoice()
    let input = try await voice.connect(session, fence: fence)
    let start = ContinuousClock.now
    let stream = Task { await desktop.watchWindow() }
    defer { stream.cancel(); input.cancel(); session.close() }

    func waitForFrame(after instant: ContinuousClock.Instant) async throws {
        for _ in 0..<250 {
            if let frame = await desktop.liveFrameTime, frame > instant { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw Guidance("No new verified window frame.")
    }
    try await waitForFrame(after: start)
    print("DUPLEX first verified frame \(start.duration(to: .now))")
    func firstRow() async throws -> Int {
        let state = try await desktop.observe(.window)
        return try #require(state.controls.compactMap { control -> Int? in
            guard control.title.hasPrefix("Observation ") else { return nil }
            return Int(control.title.dropFirst("Observation ".count))
        }.min())
    }
    let first = try await firstRow()
    _ = try await voice.say("Scroll", in: clips, input: input, session: session, fence: fence)
    try #require(try await firstRow() == first)
    var row = first
    for (phrase, down) in DesktopVoice.scrolls {
        let before = ContinuousClock.now
        _ = try await voice.say(phrase, in: clips, input: input, session: session, fence: fence)
        let next = try await firstRow()
        try #require(down ? next > row : next < row)
        try await waitForFrame(after: before)
        row = next
    }
    try #require(row == first)
    let edge = try await voice.say("Again", in: clips, input: input, session: session, fence: fence)
    try #require(edge == "Already at the top.")
    try #require(try await firstRow() == first)
    for (command, code) in [("placard", "ORCHID"), ("change", "MAPLE")] {
        let before = ContinuousClock.now
        try await signal(command)
        try await waitForFrame(after: before)
        let screen = try await desktop.observe(.window)
        try #require(!screen.controls.contains { $0.label.contains(code) })
        let answer = try await voice.say("What is the project code", in: clips, input: input, session: session, fence: fence)
        try #require(answer.uppercased().contains(code))
    }
    // No static label lookup can resolve a row association. Change the
    // answer in place and ask the very same question in this live session.
    let cities = ["oslo", "lima", "tokyo"]
    for (command, city) in [("departures", "lima"), ("reschedule", "oslo")] {
        let before = ContinuousClock.now
        try await signal(command)
        try await waitForFrame(after: before)
        let state = try await desktop.observe(.window)
        try #require(!state.controls.contains { item in cities.contains(where: item.label.words.contains) })
        let answer = try await voice.say(DesktopVoice.departures, in: clips, input: input, session: session, fence: fence)
        #expect(cities.filter { answer.words.split(separator: " ").contains(Substring($0)) } == [city])
    }
    // An open-ended question, not an exact key-value or row lookup. This
    // exercises the local image model twice without restarting the stream.
    for (command, hour) in [("bus", "4"), ("later", "7")] {
        let before = ContinuousClock.now
        try await signal(command)
        try await waitForFrame(after: before)
        let state = try await desktop.observe(.window)
        try #require(!state.controls.contains { $0.label.words.contains("departs") })
        let answer = try await voice.say(DesktopVoice.bus, in: clips, input: input, session: session, fence: fence)
        let times = answer.lowercased().matches(of: /\b(\d{1,2})(?::00)?\s*p\.?m\b/).map { String($0.1) }
        #expect(times == [hour])
    }
    try await signal("reveal")
    for _ in 0..<150 {
        if await desktop.waitingForWindow { break }
        try await Task.sleep(for: .milliseconds(20))
    }
    try #require(await desktop.waitingForWindow)
    try #require(await desktop.liveFrameTime == nil)
    let resumed = ContinuousClock.now
    try await signal("conceal")
    try await signal("focus")
    try await waitForFrame(after: resumed)
    print("DUPLEX protected field suspended and resumed capture")
    stream.cancel()
    await stream.value
    #expect(await !desktop.waitingForWindow)
    #expect(await desktop.liveFrameTime == nil)
}
