import CohereMetal
import Foundation
@testable import SkydiveCore
import Testing
@testable import SkydiveMac
@testable import SkydiveSpeech

/// The only substitutes are a file microphone and a browser made of rendered
/// pages. Real transcripts drive the page changes; the model never sees the
/// fixture's expected actions or answers. There is no OS input or capture.
private actor Pages: Workspace {
    private let app = App("Safari", bundle: "com.apple.Safari", pid: 52)
    private let reader: LocalIntelligence
    private let top, bottom, previous: Data
    private var isBottom = false
    private var isPrevious = false
    private(set) var steps = [String]()

    init(reader: LocalIntelligence) throws {
        self.reader = reader
        top = try labelImage(["Project code: INDIGO", "Shipping fee: $3.00", "Seats: 26"], dark: false)
        bottom = try labelImage(["Project code: CONDOR", "Shipping fee: $8.50", "Price: $12", "Price: $26",
                                 "Final total: $46.50"], dark: true)
        previous = try labelImage(["Boarding: 7:40 PM", "Departure gate: B12", "Arrival gate: C4"], dark: false)
    }

    func resolve(_ name: String) -> App? { nil }
    func visualTarget(named: String, on: Screen) -> Control? { nil }
    func observe(_ detail: ScreenDetail, expecting: App?) -> Screen {
        Screen(app: app, window: isPrevious ? "Train" : "Project", windowID: 8,
               documentURL: URL(string: isPrevious ? "https://example.invalid/trains" : "https://example.invalid/order"))
    }

    func perform(_ permit: Permit, speed: CursorSpeed) throws -> ResultState {
        switch permit.proposal.action {
        case .scroll(let direction, _) where !isPrevious && (direction == .top || direction == .bottom):
            steps.append(direction.rawValue)
            isBottom = direction == .bottom
            return .verifiedIn(app, windowID: 8)
        case .key(let key) where key == (isPrevious ? .forward : .back):
            steps.append(key.rawValue)
            isPrevious.toggle()
            return .navigated(try #require(WindowProof(observe(.window, expecting: nil))))
        default:
            steps.append("unexpected")
            throw Guidance("Unrecognized movement on simulated page")
        }
    }

    func answer(_ question: String, on screen: Screen) async throws -> String {
        try #require(WindowProof(screen) == WindowProof(observe(.window, expecting: nil)))
        let image = isPrevious ? previous : (isBottom ? bottom : top)
        return try await reader.answer(question, image: image, screen: screen)
    }
}

private let recordings = ProcessInfo.processInfo.environment["SKYDIVE_SPOKEN_SET"].map { URL(filePath: $0) }

@MainActor
@Test(.enabled(if: recordings?.lastPathComponent == "answers"))
func spokenScreenAnswers() async throws {
    struct Request: Decodable { let phrase, action, answer: String }
    let fixtures = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "SkydiveCoreTests/Fixtures/spoken-answers.json")
    let requests = try JSONDecoder().decode([Request].self, from: Data(contentsOf: fixtures))
    let folder = try #require(recordings)
    let executable = try #require(ProcessInfo.processInfo.environment["SKYDIVE_TEST_ENGINE"])
    let reader = LocalIntelligence(executable: URL(filePath: executable), planning: .gemma)
    for voice in ["Samantha", "Aman", "Daniel"] {
        let pages = try Pages(reader: reader)
        let session = Session(workspace: pages, reasoning: ExactOnly())
        let source = DesktopVoice()
        let input = try await source.connect(session, fence: InputFence())
        defer { input.cancel(); session.close() }
        var times = [Double]()
        for (index, request) in requests.enumerated() {
            let audio = try AudioLoader.load16kMono(url: folder.appending(path: "\(voice)/\(index).aiff"))
            let initial = await pages.steps.count
            var heard = [String](), finished: ContinuousClock.Instant?
            input.onTranscript = { text in
                heard.append(text)
                session.submit(text, origin: .liveMic)
            }
            session.onChange = { phase in if case .result = phase { finished = .now } }
            let start = ContinuousClock.now
            try await source.play(audio, from: start)
            for _ in 0..<500 where heard.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
            let phase = try await session.settleDesktopStep(timeout: .seconds(30))
            let steps = Array(await pages.steps.dropFirst(initial))
            let answer = if case .result(let text) = phase { text } else { "" }
            let matched = heard.count == 1 && session.hasAnswer && answer == request.answer &&
                steps == (request.action.isEmpty ? [] : [request.action])
            if matched, let finished {
                let end = start + .nanoseconds(audio.count * 62_500)
                times.append(end.duration(to: finished) / .milliseconds(1))
            }
            #expect(matched, "\(voice): \(request.phrase) → \(heard), \(steps), \(phase)")
            #expect(input.status == .recording)
        }
        times.sort()
        print("SPOKEN-READ \(voice) exact=\(times.count)/\(requests.count) median=\(times.isEmpty ? 0 : Int(times[times.count / 2]))ms")
    }
    await reader.releaseIfIdle()
}
